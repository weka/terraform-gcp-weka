package tag_replacements

import (
	"context"
	"errors"
	"fmt"
	"maps"

	compute "cloud.google.com/go/compute/apiv1"
	"cloud.google.com/go/compute/apiv1/computepb"
	"github.com/rs/zerolog/log"
	"github.com/weka/gcp-tf/modules/deploy_weka/cloud-functions/common"
	"github.com/weka/go-cloud-lib/protocol"
)

// The label must mirror only the latest scale down run: scale_up creates a replacement for every labeled backend.
func TagReplacements(ctx context.Context, project, zone, clusterName string, failedToDeactivate []protocol.HgInstance) ([]string, error) {
	instances, err := common.GetInstancesByClusterLabel(ctx, project, zone, clusterName)
	if err != nil {
		return nil, fmt.Errorf("failed getting instances by cluster label: %w", err)
	}

	// matched by IP: fetch sends HgInstance.Id formatted from the *uint64 pointer, not the instance id
	failedIps := make(map[string]bool, len(failedToDeactivate))
	for _, instance := range failedToDeactivate {
		failedIps[instance.PrivateIp] = true
	}

	var tagged []string
	var toUpdate []*computepb.Instance
	for _, instance := range instances {
		if len(instance.NetworkInterfaces) == 0 {
			continue
		}
		failed := failedIps[instance.NetworkInterfaces[0].GetNetworkIP()]
		if failed {
			tagged = append(tagged, instance.GetName())
		}
		if _, labeled := instance.Labels[common.WekaReplaceLabelKey]; labeled != failed {
			toUpdate = append(toUpdate, instance)
		}
	}
	if len(toUpdate) == 0 {
		return tagged, nil
	}

	client, err := compute.NewInstancesRESTClient(ctx)
	if err != nil {
		return nil, fmt.Errorf("NewInstancesRESTClient: %w", err)
	}
	defer client.Close()

	var errs []error
	for _, instance := range toUpdate {
		labels := maps.Clone(instance.Labels)
		if _, labeled := labels[common.WekaReplaceLabelKey]; labeled {
			delete(labels, common.WekaReplaceLabelKey)
		} else {
			labels[common.WekaReplaceLabelKey] = "true"
		}
		_, setErr := client.SetLabels(ctx, &computepb.SetLabelsInstanceRequest{
			Project:  project,
			Zone:     zone,
			Instance: instance.GetName(),
			InstancesSetLabelsRequestResource: &computepb.InstancesSetLabelsRequest{
				Labels:           labels,
				LabelFingerprint: instance.LabelFingerprint,
			},
		})
		if setErr != nil {
			errs = append(errs, fmt.Errorf("instance %s: %w", instance.GetName(), setErr))
			continue
		}
		log.Info().Msgf("Toggled %s label on instance %s", common.WekaReplaceLabelKey, instance.GetName())
	}
	return tagged, errors.Join(errs...)
}
