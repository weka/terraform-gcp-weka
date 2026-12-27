package weka_home

import (
	"context"
	"encoding/json"
	"fmt"
	"path"
	"regexp"
	"strconv"
	"time"

	"cloud.google.com/go/compute/apiv1/computepb"
	"cloud.google.com/go/storage"
	"github.com/rs/zerolog/log"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"github.com/weka/gcp-tf/modules/deploy_weka/cloud-functions/common"
	"github.com/weka/go-cloud-lib/lib/weka"
	"github.com/weka/go-cloud-lib/protocol"
	"github.com/weka/go-cloud-lib/wekahome"
)

type Config struct {
	Project       string
	Zone          string
	Region        string
	ClusterName   string
	Bucket        string
	StateObject   string
	SecretId      string
	ModuleVersion string
	BaseUrl       string
	ProxyUrl      string
	PartnerId     string

	InstanceGroup        string
	UsernameId           string
	DeploymentPasswordId string
	AdminPasswordId      string

	ClientsName             string
	DataServicesName        string
	NfsProtocolGatewaysName string
	SmbProtocolGatewaysName string
	S3ProtocolGatewaysName  string
}

type secretStore struct {
	secretId string
	loaded   *wekahome.Credentials
}

func (s *secretStore) Load(ctx context.Context) (creds wekahome.Credentials, found bool, err error) {
	if s.loaded != nil {
		return *s.loaded, true, nil
	}
	payload, err := common.GetSecret(ctx, s.secretId)
	if status.Code(err) == codes.NotFound {
		return creds, false, nil
	}
	if err != nil {
		return
	}
	if err = json.Unmarshal([]byte(payload), &creds); err != nil {
		return creds, false, fmt.Errorf("failed parsing weka home credentials: %w", err)
	}
	s.loaded = &creds
	return creds, true, nil
}

func (s *secretStore) Save(ctx context.Context, creds wekahome.Credentials) error {
	payload, err := json.Marshal(creds)
	if err != nil {
		return err
	}
	return common.SetSecretVersion(ctx, s.secretId, string(payload))
}

func Report(ctx context.Context, cfg Config) error {
	base := wekahome.Snapshot{
		TfVersion:        cfg.ModuleVersion,
		ModuleName:       "terraform-gcp-weka",
		DeploymentMethod: "terraform",
		Provider:         "gcp",
		Region:           cfg.Region,
		Zone:             cfg.Zone,
		PartnerId:        cfg.PartnerId,
		ClusterId:        clusterGuid(ctx, cfg),
	}

	filters := []struct {
		role   wekahome.Role
		filter string
	}{
		{wekahome.RoleBackend, labelFilter(common.WekaClusterLabelKey, cfg.ClusterName)},
		{wekahome.RoleClient, nameFilter(cfg.ClientsName, "-")},
		{wekahome.RoleDataServices, nameFilter(cfg.DataServicesName, "-instance-")},
		{wekahome.RoleNfs, labelFilter(common.WekaProtocolGwLabelKey, cfg.NfsProtocolGatewaysName)},
		{wekahome.RoleSmb, nameFilter(cfg.SmbProtocolGatewaysName, "-instance-")},
		{wekahome.RoleS3, nameFilter(cfg.S3ProtocolGatewaysName, "-instance-")},
	}
	var sources []wekahome.Source
	for _, f := range filters {
		if f.filter == "" {
			continue
		}
		sources = append(sources, wekahome.Source{Role: f.role, List: func(ctx context.Context) ([]wekahome.Instance, error) {
			instances, err := common.GetInstancesByFilter(ctx, cfg.Project, cfg.Zone, f.filter)
			if err != nil {
				return nil, err
			}
			converted := make([]wekahome.Instance, 0, len(instances))
			for _, instance := range instances {
				converted = append(converted, toInstance(instance))
			}
			return converted, nil
		}})
	}

	snapshot, err := wekahome.BuildSnapshot(ctx, base, sources)
	if err != nil {
		return err
	}
	store := &secretStore{secretId: cfg.SecretId}
	_, found, err := store.Load(ctx)
	if err != nil {
		return err
	}
	if !found {
		unlock, err := lockRegistration(ctx, cfg.Bucket)
		if err != nil {
			return err
		}
		defer unlock()
	}
	return wekahome.Report(ctx, cfg.BaseUrl, cfg.ProxyUrl, store, snapshot)
}

// lockRegistration keeps overlapping first reports from each registering a deployment: Secret Manager cannot add a
// version conditionally, so only the lock holder may register, and wekahome.Report reloads the secret under the lock
func lockRegistration(ctx context.Context, bucket string) (unlock func(), err error) {
	client, err := storage.NewClient(ctx)
	if err != nil {
		return nil, err
	}
	const object = "weka-home-registration"
	id, err := common.Lock(client, ctx, bucket, object)
	if err != nil {
		client.Close()
		return nil, fmt.Errorf("skipping report, another run holds the WEKA Home registration lock: %w", err)
	}
	return func() {
		// a canceled request must still release the lock, or first reports skip until it goes stale
		_ = common.UnlockBucket(context.WithoutCancel(ctx), client, bucket, object, id)
		client.Close()
	}, nil
}

// clusterGuid reads the GUID from the cluster once and caches it in the state.
func clusterGuid(ctx context.Context, cfg Config) string {
	state, err := common.GetClusterState(ctx, cfg.Bucket, cfg.StateObject)
	if err != nil {
		log.Warn().Err(err).Msg("failed reading cluster state, reporting without cluster id")
		return ""
	}
	if state.ClusterGuid != "" || !state.Clusterized {
		return state.ClusterGuid
	}

	jpool, err := common.GetWekaJrpcPool(ctx, cfg.Project, cfg.Zone, cfg.InstanceGroup, cfg.UsernameId, cfg.DeploymentPasswordId, cfg.AdminPasswordId)
	if err != nil {
		log.Warn().Err(err).Msg("failed connecting to the cluster, reporting without cluster id")
		return ""
	}
	var wekaStatus protocol.WekaStatus
	if err = jpool.Call(weka.JrpcStatus, struct{}{}, &wekaStatus); err != nil || wekaStatus.Guid == "" {
		log.Warn().Err(err).Msg("failed reading the cluster guid, reporting without cluster id")
		return ""
	}
	if err = common.UpdateStateClusterGuid(ctx, cfg.Bucket, cfg.StateObject, wekaStatus.Guid); err != nil {
		log.Warn().Err(err).Msg("failed saving the cluster guid in the state")
	}
	return wekaStatus.Guid
}

func labelFilter(key, value string) string {
	if value == "" {
		return ""
	}
	return fmt.Sprintf("labels.%s=%s", key, value)
}

// clients carry no label of their own, and the instances that google_compute_instance_from_template creates
// (data services, SMB and S3 gateways) lose their template's labels, so these are matched by the names their modules give them
func nameFilter(name, separator string) string {
	if name == "" {
		return ""
	}
	return fmt.Sprintf(`name eq "%s%s[0-9]+"`, regexp.QuoteMeta(name), separator)
}

func toInstance(instance *computepb.Instance) wekahome.Instance {
	return wekahome.Instance{
		InstanceId:        strconv.FormatUint(instance.GetId(), 10),
		InstanceType:      path.Base(instance.GetMachineType()),
		TfVersion:         metadataValue(instance, "weka_module_version"),
		PartnerId:         instance.GetLabels()["goog-partner-solution"],
		MaintenanceEvents: maintenanceEvents(instance),
	}
}

func metadataValue(instance *computepb.Instance, key string) string {
	for _, item := range instance.GetMetadata().GetItems() {
		if item.GetKey() == key {
			return item.GetValue()
		}
	}
	return ""
}

func maintenanceEvents(instance *computepb.Instance) []wekahome.MaintenanceEvent {
	maintenance := instance.GetResourceStatus().GetUpcomingMaintenance()
	if maintenance == nil {
		return nil
	}
	kind := wekahome.MaintenanceStop
	if instance.GetScheduling().GetOnHostMaintenance() == computepb.Scheduling_MIGRATE.String() {
		kind = wekahome.MaintenanceLiveMigrate
	}
	eventStatus := wekahome.MaintenanceScheduled
	if maintenance.GetMaintenanceStatus() == computepb.UpcomingMaintenance_ONGOING.String() {
		eventStatus = wekahome.MaintenanceInProgress
	}
	return []wekahome.MaintenanceEvent{{
		Kind:          kind,
		Status:        eventStatus,
		ProviderType:  maintenance.GetType(),
		WindowStart:   parseTime(maintenance.GetWindowStartTime()),
		WindowEnd:     parseTime(maintenance.GetWindowEndTime()),
		LatestStart:   parseTime(maintenance.GetLatestWindowStartTime()),
		CanReschedule: maintenance.CanReschedule,
		Reasons:       maintenance.GetMaintenanceReasons(),
	}}
}

func parseTime(value string) *time.Time {
	t, err := time.Parse(time.RFC3339, value)
	if err != nil {
		return nil
	}
	return &t
}
