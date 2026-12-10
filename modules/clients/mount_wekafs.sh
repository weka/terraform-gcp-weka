echo "$(date -u): before weka agent installation"

INSTALLATION_PATH="/tmp/weka"
mkdir -p $INSTALLATION_PATH
cd $INSTALLATION_PATH


backend_lb_host=${backend_lb_ip}
[[ $backend_lb_host == *:* ]] && backend_lb_host="[$backend_lb_host]"

# install weka using backend lb ip
function retry_weka_install {
  retry_max=60
  retry_sleep=45
  count=$retry_max

  while [ $count -gt 0 ]; do
      curl --fail -g -o install_script.sh $backend_lb_host:14000/dist/v1/install && break
      count=$(($count - 1))
      echo "Retrying weka install from ${backend_lb_ip} in $retry_sleep seconds..."
      sleep $retry_sleep
  done
  [ $count -eq 0 ] && {
      echo "weka install failed after $retry_max attempts"
      echo "$(date -u): weka install failed"
      return 1
  }
  chmod +x install_script.sh && WEKA_CGROUPS_MODE="${weka_cgroups_mode}" ./install_script.sh
  return 0
}

retry_weka_install

echo "$(date -u): weka agent installation complete"

FILESYSTEM_NAME=default # replace with a different filesystem at need
MOUNT_POINT=/mnt/weka # replace with a different mount point at need
mkdir -p $MOUNT_POINT

weka local stop && weka local rm -f --all

FRONTEND_CONTAINER_CORES_NUM="${frontend_container_cores_num}"

nics=$(ip -o link show | awk -F ': ' '!/docker0/ && $2 != "lo" {print $2}' | sort)
first_interface=$(echo "$nics" | head -n 1)
first_interface_ip=$(ip -4 -o addr show $first_interface scope global | awk '{print $4}' | cut -d/ -f1)
dpdk_nets=""
if [ -z "$first_interface_ip" ]; then
  first_interface_ip=$(ip -6 -o addr show $first_interface scope global | awk '{print $4}' | cut -d/ -f1 | head -1)
  # no ipv4: name the data nics explicitly so dpdk cannot take the management nic
  for nic in $(echo "$nics" | tail -n +2); do
    dpdk_nets="$dpdk_nets -o net=$nic"
  done
fi

function retry {
  local retry_max=$1
  local retry_sleep=$2
  shift 2
  local count=$retry_max
  while [ $count -gt 0 ]; do
      "$@" && break
      count=$(($count - 1))
      echo "Retrying $* in $retry_sleep seconds..."
      sleep $retry_sleep
  done
  [ $count -eq 0 ] && {
      echo "Retry failed [$retry_max]: $*"
      echo "$(date -u): retry failed"
      return 1
  }
  return 0
}

mount_command="mount -t wekafs -o net=udp $backend_lb_host/$FILESYSTEM_NAME $MOUNT_POINT"
if [[ ${clients_use_dpdk} == true ]]; then
  mount_dpdk_base_memory_mb=""
  if [ ${dpdk_base_memory_mb} -gt 0 ]; then
      mount_dpdk_base_memory_mb="-o dpdk_base_memory_mb=${dpdk_base_memory_mb}"
  fi
  mount_command="mount -t wekafs -o num_cores=$FRONTEND_CONTAINER_CORES_NUM -o mgmt_ip=$first_interface_ip$dpdk_nets $backend_lb_host/$FILESYSTEM_NAME $MOUNT_POINT $mount_dpdk_base_memory_mb"
fi

retry 60 45 $mount_command
echo "$(date -u): wekafs mount complete"

rm -rf $INSTALLATION_PATH
echo "$(date -u): client setup complete"
