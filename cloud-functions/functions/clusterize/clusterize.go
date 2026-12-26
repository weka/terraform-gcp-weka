package clusterize

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"

	"github.com/weka/go-cloud-lib/functions_def"

	"github.com/lithammer/dedent"
	"github.com/rs/zerolog/log"
	"github.com/weka/gcp-tf/modules/deploy_weka/cloud-functions/common"
	"github.com/weka/gcp-tf/modules/deploy_weka/cloud-functions/functions/gcp_functions_def"
	"github.com/weka/gcp-tf/modules/deploy_weka/cloud-functions/functions/report"
	"github.com/weka/go-cloud-lib/clusterize"
	cloudCommon "github.com/weka/go-cloud-lib/common"
	"github.com/weka/go-cloud-lib/protocol"
	"github.com/weka/go-cloud-lib/utils"
)

type ClusterizationParams struct {
	Project              string
	Region               string
	Zone                 string
	UsernameId           string
	AdminPasswordId      string
	DeploymentPasswordId string
	Bucket               string
	StateObject          string
	Vm                   protocol.Vm
	Cluster              clusterize.ClusterParams
	Obs                  protocol.ObsParams
	// root url for cloud function calls' definitions
	CloudFuncRootUrl string
	NvmesNum         int
	NFSParams        protocol.NFSParams
	NFSStateObject   string
	BackendLbIp      string
}

func GetSelfDeletingScriptWithReport(message, cloudFuncRootUrl string, vm protocol.Vm) string {
	funcDef := gcp_functions_def.NewFuncDef(cloudFuncRootUrl)
	reportFunctionDef := funcDef.GetFunctionCmdDefinition(functions_def.Report)

	s := `
	#!/bin/bash

	instance_name=%s

	# report function definition
	%s

	PROTOCOL="%s"
	report "{\"hostname\": \"$HOSTNAME\", \"protocol\": \"$PROTOCOL\", \"type\": \"progress\", \"message\": \"Self-terminating: %s\"}"

	self_deleting() {
		echo "self deleting..."
		zone=$(curl -X GET http://metadata.google.internal/computeMetadata/v1/instance/zone -H 'Metadata-Flavor: Google')
		gcloud compute instances update $instance_name --no-deletion-protection --zone=$zone
		gcloud --quiet compute instances delete $instance_name --zone=$zone
	}

	self_deleting || shutdown -P
	`
	return fmt.Sprintf(dedent.Dedent(s), vm.Name, reportFunctionDef, vm.Protocol, message)
}

func ReportErrorAndTerminateInstance(ctx context.Context, p ClusterizationParams, err error) error {
	object := p.StateObject
	if p.Vm.Protocol == protocol.NFS {
		object = p.NFSStateObject
	}
	msg := fmt.Sprintf("Terminating instance due to error: %v", err)
	common.ReportMsg(ctx, p.Vm.Name, p.Bucket, object, "progress", msg)

	_, errs := common.TerminateInstances(ctx, p.Project, p.Zone, []string{p.Vm.Name})
	if len(errs) > 0 {
		err := fmt.Errorf("failed to terminate instance %s: %s", p.Vm.Name, errs[0])
		log.Error().Err(err).Send()
		common.ReportMsg(ctx, p.Vm.Name, p.Bucket, object, "progress", err.Error())
		return err
	}
	return nil
}

func NFSClusterize(ctx context.Context, p ClusterizationParams) (clusterizeScript string) {
	nfsInterfaceGroupName := os.Getenv("NFS_INTERFACE_GROUP_NAME")
	nfsProtocolgwsNum, _ := strconv.Atoi(os.Getenv("NFS_PROTOCOL_GATEWAYS_NUM"))
	nfsSecondaryIpsNum, _ := strconv.Atoi(os.Getenv("NFS_SECONDARY_IPS_NUM"))

	funcDef := gcp_functions_def.NewFuncDef(p.CloudFuncRootUrl)
	reportFunction := funcDef.GetFunctionCmdDefinition(functions_def.Report)

	state, err := common.AddInstanceToStateInstances(ctx, p.Bucket, p.NFSStateObject, p.Vm)
	if err != nil {
		var e *common.ExtraInstanceForClusterizationError
		if errors.As(err, &e) {
			err1 := ReportErrorAndTerminateInstance(ctx, p, err)
			if err1 != nil {
				log.Error().Err(err1).Send()
				return GetSelfDeletingScriptWithReport(err.Error(), p.CloudFuncRootUrl, p.Vm)
			}
			return
		}
		clusterizeScript = cloudCommon.GetErrorScript(err, reportFunction, p.Vm.Protocol)
		return
	}

	err = common.SetDeletionProtection(ctx, p.Project, p.Zone, p.Bucket, p.NFSStateObject, p.Vm.Name)
	if err != nil {
		clusterizeScript = cloudCommon.GetErrorScript(err, reportFunction, p.Vm.Protocol)
		return
	}

	msg := fmt.Sprintf("This (%s) is nfs instance %d/%d that is ready for joining the interface group", p.Vm.Name, len(state.Instances), nfsProtocolgwsNum)
	log.Info().Msgf(msg)
	if len(state.Instances) != nfsProtocolgwsNum {
		clusterizeScript = cloudCommon.GetScriptWithReport(msg, reportFunction, p.Vm.Protocol)
		return
	}

	var containersUid []string
	var nicNames []string
	for _, instance := range state.Instances {
		containersUid = append(containersUid, instance.ContainerUid)
		nicNames = append(nicNames, instance.NicName)
	}

	// TODO: add nfsSecondaryIpsNum check
	secondaryIps := make([]string, 0, nfsSecondaryIpsNum)

	nfsParams := protocol.NFSParams{
		InterfaceGroupName: nfsInterfaceGroupName,
		SecondaryIps:       secondaryIps,
		ContainersUid:      containersUid,
		NicNames:           nicNames,
		HostsNum:           nfsProtocolgwsNum,
	}

	scriptGenerator := clusterize.ConfigureNfsScriptGenerator{
		Params:         nfsParams,
		FuncDef:        funcDef,
		LoadBalancerIP: p.BackendLbIp,
		Name:           p.Vm.Name,
	}

	err = common.UpdateStateNfsMigrated(ctx, p.Bucket, p.NFSStateObject)
	if err != nil {
		clusterizeScript = cloudCommon.GetErrorScript(err, reportFunction, p.Vm.Protocol)
		return
	}
	clusterizeScript = scriptGenerator.GetNFSSetupScript()
	log.Info().Msg("Clusterization script for NFS generated")
	return
}

func Clusterize(ctx context.Context, p ClusterizationParams) (clusterizeScript string) {
	funcDef := gcp_functions_def.NewFuncDef(p.CloudFuncRootUrl)
	reportFunction := funcDef.GetFunctionCmdDefinition(functions_def.Report)

	state, err := common.AddInstanceToStateInstances(ctx, p.Bucket, p.StateObject, p.Vm)
	if err != nil {
		var e *common.ExtraInstanceForClusterizationError
		if errors.As(err, &e) {
			err1 := ReportErrorAndTerminateInstance(ctx, p, err)
			if err1 != nil {
				log.Error().Err(err1).Send()
				return GetSelfDeletingScriptWithReport(err.Error(), p.CloudFuncRootUrl, p.Vm)
			}
			return
		}
		clusterizeScript = cloudCommon.GetErrorScript(err, reportFunction, p.Vm.Protocol)
		return
	}

	err = common.SetDeletionProtection(ctx, p.Project, p.Zone, p.Bucket, p.StateObject, p.Vm.Name)
	if err != nil {
		clusterizeScript = cloudCommon.GetErrorScript(err, reportFunction, p.Vm.Protocol)
		return
	}

	msg := fmt.Sprintf("This (%s) is instance %d/%d that is ready for clusterization", p.Vm.Name, len(state.Instances), state.ClusterizationTarget)
	log.Info().Msgf(msg)
	if len(state.Instances) != p.Cluster.ClusterizationTarget {
		clusterizeScript = cloudCommon.GetScriptWithReport(msg, reportFunction, p.Vm.Protocol)
		return
	}

	if p.Cluster.SetObs {
		if p.Obs.Name == "" {
			p.Obs.Name = strings.Join([]string{p.Project, p.Cluster.Prefix, p.Cluster.ClusterName, "obs"}, "-")
			err = common.CreateBucket(ctx, p.Project, p.Region, p.Obs.Name)
			if err != nil {
				log.Error().Err(err).Send()
				err = report.Report(
					ctx,
					protocol.Report{
						Type:     "error",
						Hostname: p.Vm.Name,
						Message:  fmt.Sprintf("Failed creating obs bucket %s: %s", p.Obs.Name, err),
					},
					p.Bucket,
					p.StateObject,
				)
				if err != nil {
					log.Error().Err(err).Send()
				}
			}
		} else {
			log.Info().Msgf("Using existing obs bucket %s", p.Obs.Name)
		}
	}

	log.Info().Msg("setting weka admin password in secrets manager")
	adminPassword := utils.GeneratePassword(16, 1, 1, 1)
	err = common.SetSecretVersion(ctx, p.AdminPasswordId, adminPassword)
	if err != nil {
		log.Error().Err(err).Send()
		clusterizeScript = cloudCommon.GetErrorScript(err, reportFunction, p.Vm.Protocol)
		return
	}

	log.Info().Msg("setting weka deployment password in secrets manager")
	wekaDeploymentPassword := utils.GeneratePassword(16, 1, 1, 1)
	err = common.SetSecretVersion(ctx, p.DeploymentPasswordId, wekaDeploymentPassword)
	if err != nil {
		log.Error().Err(err).Send()
		clusterizeScript = cloudCommon.GetErrorScript(err, reportFunction, p.Vm.Protocol)
		return
	}

	instancesNames := common.GetInstancesNames(state.Instances)
	ips := common.GetBackendsIps(ctx, p.Project, p.Zone, instancesNames)

	clusterParams := p.Cluster
	clusterParams.VMNames = instancesNames
	clusterParams.IPs = ips
	clusterParams.ObsScript = GetObsScript(p.Obs)
	clusterParams.FindDrivesScript = dedent.Dedent(common.FindDrivesScript)
	clusterParams.InstallDpdk = true
	if p.NvmesNum > 8 {
		clusterParams.PostClusterCreationScript = GetPostClusterCreationScript(p.Cluster.ClusterizationTarget, p.NvmesNum)
	}

	scriptGenerator := clusterize.ClusterizeScriptGenerator{
		Params:  clusterParams,
		FuncDef: funcDef,
	}
	clusterizeScript = scriptGenerator.GetClusterizeScript()

	log.Info().Msg("Clusterization script generated")
	return
}

func GetObsScript(obsParams protocol.ObsParams) string {
	template := `
	OBS_NAME="%s"

	weka fs tier s3 add gcp-bucket --hostname storage.googleapis.com --port 443 --bucket "$OBS_NAME" --protocol https --auth-method AWSSignature4
	weka fs tier s3 attach default gcp-bucket
	`
	return fmt.Sprintf(
		dedent.Dedent(template), obsParams.Name,
	)
}

func GetPostClusterCreationScript(clusterizationTarget, nvmesNum int) string {
	template := `
	DRIVE_PROCESSES=%d # UDP and DPDK
	NVMES_PER_MACHINE=%d
	function drive_process_starts() {
		weka cluster process -J 2>/dev/null | jq -c '[.[] | select(.container_name == "drives0") | {status, started: ((((.up_since // "")[0:19] + "Z") | fromdateiso8601?) // 0)}]' 2>/dev/null
	}

	function apply_drive_containers() {
		# a restart can finish between two polls, so wait for each drive process to come UP with a start newer than any before the apply instead of watching for DOWN
		started_before=""
		for attempt in $(seq 1 12); do
			started_before=$(drive_process_starts | jq '[.[].started] | max // empty' 2>/dev/null)
			[ -n "$started_before" ] && break
			sleep 5
		done
		# with no baseline, clock skew can only make the wait time out, never accept processes that did not restart
		started_before=${started_before:-$(date -u +%%s)}
		weka cluster container apply -f --all
		deadline=$((SECONDS + 900))
		while true; do
			count=$(drive_process_starts | jq --argjson since "$started_before" '[.[] | select(.status == "UP" and .started > $since)] | length' 2>/dev/null)
			count=${count:-0}
			[ "$count" -ge $DRIVE_PROCESSES ] && return 0
			if [ $SECONDS -ge $deadline ]; then
				report "{\"hostname\": \"$HOSTNAME\", \"type\": \"error\", \"message\": \"Only $count of $DRIVE_PROCESSES drive processes restarted and came UP within 15 minutes of container apply\"}"
				return 1
			fi
			echo "Waiting for apply to finish: $count of $DRIVE_PROCESSES drive processes restarted and UP"
			sleep 5
		done
	}

	if [ $NVMES_PER_MACHINE -ge 24 ]; then
		echo "Disabling NVMEs"
		weka debug config override clusterInfo.nvmeEnabled false
	fi

	echo "Running disks override"
	weka debug override add --key override_max_disks_in_node --value 32
	weka cluster container | grep drives0 | awk '{print $1}' | xargs -IH weka cluster container dedicate H off
	apply_drive_containers || return 1
	weka cluster container | grep drives0 | awk '{print $1}' | xargs -IH weka cluster container dedicate H on
	apply_drive_containers
	`
	return fmt.Sprintf(
		dedent.Dedent(template), clusterizationTarget*2, nvmesNum,
	)
}
