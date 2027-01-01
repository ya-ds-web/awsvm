#!/data/data/com.termux/files/usr/bin/bash
# awsvm.sh - create or pick a small EC2 VM, SSH into it, stop it when SSH closes.
#
# First run:  creates a VM and connects.
# Later runs: lists the VMs this script created and asks which one to open
#             or delete.

set -uo pipefail

REGION="eu-central-1"
# Types you can pick when creating a VM: type|processor|details. The first is
# the default. Keep this list the same as "OnlySmallInstances" in the IAM
# policy: AWS refuses to launch any type that isn't listed there.
INSTANCE_TYPES=(
  "t3.micro|x86_64|2 vCPU, 1 GB RAM, Intel"
  "t3.small|x86_64|2 vCPU, 2 GB RAM, Intel"
  "t4g.micro|arm64|2 vCPU, 1 GB RAM, ARM"
  "t4g.small|arm64|2 vCPU, 2 GB RAM, ARM"
)
IMAGE_PREFIX="resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default"
SSH_USER="ec2-user"
TAG="awsvm"                       # marks everything this script creates
KEY_FILE="$HOME/.ssh/awsvm"
KNOWN_HOSTS="$HOME/.ssh/awsvm_known_hosts"

export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION" AWS_PAGER=""

ACTIVE_ID=""                      # VM to stop when the script ends
SG_ID=""

say()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mError:\033[0m %s\n' "$*" >&2; exit 1; }

# --- stopping -------------------------------------------------------------

vm_state() {
  aws ec2 describe-instances --instance-ids "$1" \
    --query 'Reservations[0].Instances[0].State.Name' --output text
}

stop_vm() {
  local id="$1"
  say "Stopping $id ..."
  if ! aws ec2 stop-instances --instance-ids "$id" >/dev/null 2>&1; then
    # A VM that is still booting can't be stopped yet: wait, then retry.
    aws ec2 wait instance-running --instance-ids "$id" 2>/dev/null
    if ! aws ec2 stop-instances --instance-ids "$id" >/dev/null; then
      warn "COULD NOT STOP $id - it may still be using credits. Run:"
      warn "  aws ec2 stop-instances --region $REGION --instance-ids $id"
      return 1
    fi
  fi
  say "Stop requested. Compute charges end once it has stopped; the disk is kept."
}

cleanup() {
  local code=$?
  trap - EXIT
  trap '' INT TERM HUP            # don't let a second Ctrl-C interrupt the stop
  [ -n "$ACTIVE_ID" ] && stop_vm "$ACTIVE_ID"
  command -v termux-wake-unlock >/dev/null && termux-wake-unlock
  exit "$code"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# --- key and firewall -----------------------------------------------------

ensure_key() {
  if [ ! -f "$KEY_FILE" ]; then
    say "Creating SSH key $KEY_FILE"
    mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
    ssh-keygen -q -t ed25519 -N "" -C "$TAG" -f "$KEY_FILE" || die "ssh-keygen failed."
  fi
  [ -f "$KEY_FILE.pub" ] || ssh-keygen -y -f "$KEY_FILE" > "$KEY_FILE.pub" ||
    die "Could not read $KEY_FILE."

  # The name includes a hash of the key, so AWS and this phone always match.
  local hash found
  hash=$(cut -d' ' -f2 "$KEY_FILE.pub" | sha256sum | cut -c1-10)
  KEY_NAME="$TAG-$hash"
  found=$(aws ec2 describe-key-pairs --filters "Name=key-name,Values=$KEY_NAME" \
    --query 'KeyPairs[].KeyName' --output text) || die "Could not list key pairs."
  if [ -z "$found" ]; then
    say "Uploading the public key to AWS as $KEY_NAME"
    aws ec2 import-key-pair --key-name "$KEY_NAME" \
      --public-key-material "fileb://$KEY_FILE.pub" >/dev/null || die "Key upload failed."
  fi
}

ensure_firewall() {
  [ -n "$SG_ID" ] && return
  local vpc
  vpc=$(aws ec2 describe-vpcs --filters Name=is-default,Values=true \
    --query 'Vpcs[].VpcId' --output text) || die "Could not look up the default VPC."
  [ -n "$vpc" ] || die "No default VPC. Create one with: aws ec2 create-default-vpc"
  SG_ID=$(aws ec2 describe-security-groups \
    --filters "Name=group-name,Values=$TAG-ssh" "Name=vpc-id,Values=$vpc" \
    --query 'SecurityGroups[].GroupId' --output text) || die "Could not list firewalls."
  if [ -z "$SG_ID" ]; then
    say "Creating firewall $TAG-ssh"
    SG_ID=$(aws ec2 create-security-group --group-name "$TAG-ssh" --vpc-id "$vpc" \
      --description "SSH from my current IP only (awsvm.sh)" \
      --query GroupId --output text) || die "Could not create the firewall."
  fi
}

# Allow SSH from the current public IP only, removing any older inbound rules.
allow_my_ip() {
  local ip rules id cidr port have=""
  ip=$(curl -4 -fsS --max-time 15 https://checkip.amazonaws.com | tr -d '[:space:]')
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { warn "Could not find your public IP."; return 1; }
  rules=$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$SG_ID" \
    --query 'SecurityGroupRules[?!IsEgress].[SecurityGroupRuleId,CidrIpv4,FromPort]' \
    --output text) || return 1

  local old=()
  while read -r id cidr port; do
    [ -n "$id" ] || continue
    if [ "$cidr" = "$ip/32" ] && [ "$port" = 22 ]; then have=1; else old+=("$id"); fi
  done <<< "$rules"

  if [ -z "$have" ]; then
    say "Allowing SSH from your IP ($ip)"
    aws ec2 authorize-security-group-ingress --group-id "$SG_ID" \
      --protocol tcp --port 22 --cidr "$ip/32" >/dev/null || return 1
  fi
  if [ ${#old[@]} -gt 0 ]; then
    aws ec2 revoke-security-group-ingress --group-id "$SG_ID" \
      --security-group-rule-ids "${old[@]}" >/dev/null || warn "Could not remove old IP rules."
  fi
  return 0
}

# --- creating and starting ------------------------------------------------

# Safety net that runs on the VM: if the phone dies or Android kills Termux,
# this script can't stop the VM, so the VM shuts itself down after about
# 15 minutes with no SSH connection. A connected but idle session is fine.
USER_DATA=$(cat <<'EOF'
#!/bin/bash
cat > /etc/ssh/sshd_config.d/10-awsvm.conf <<'CONF'
ClientAliveInterval 60
ClientAliveCountMax 15
CONF
systemctl restart sshd

cat > /usr/local/sbin/awsvm-idle-stop <<'SCRIPT'
#!/bin/bash
stamp=/run/awsvm-last-ssh
if [ ! -e "$stamp" ] || [ -n "$(ss -Htn state established '( sport = :22 )')" ]; then
  touch "$stamp"
elif [ $(( $(date +%s) - $(stat -c %Y "$stamp") )) -ge 840 ]; then
  shutdown -h now
fi
SCRIPT
chmod 755 /usr/local/sbin/awsvm-idle-stop

cat > /etc/systemd/system/awsvm-idle-stop.service <<'UNIT'
[Unit]
Description=Stop the VM when nobody is connected over SSH
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/awsvm-idle-stop
UNIT
cat > /etc/systemd/system/awsvm-idle-stop.timer <<'UNIT'
[Unit]
Description=Check for SSH connections every minute
[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now awsvm-idle-stop.timer
EOF
)

# Sets INSTANCE_TYPE and the matching IMAGE (ARM types need an ARM image).
choose_type() {
  local i type arch details pick
  printf '\nInstance type:\n'
  for i in "${!INSTANCE_TYPES[@]}"; do
    IFS='|' read -r type arch details <<< "${INSTANCE_TYPES[$i]}"
    printf '  %d) %-10s %s\n' "$((i + 1))" "$type" "$details"
  done
  printf '  q) Quit without creating\n\n'
  while true; do
    read -r -p "Which type? [1] " pick || exit 0
    pick=${pick:-1}
    case "$pick" in q|Q) exit 0 ;; esac
    if [[ "$pick" =~ ^[1-9][0-9]?$ ]] && [ "$pick" -le "${#INSTANCE_TYPES[@]}" ]; then
      IFS='|' read -r INSTANCE_TYPE arch details <<< "${INSTANCE_TYPES[$((pick - 1))]}"
      IMAGE="$IMAGE_PREFIX-$arch"
      return
    fi
    echo "Enter a number from 1 to ${#INSTANCE_TYPES[@]}, or q."
  done
}

create_vm() {
  local name="$TAG-$(date +%Y%m%d-%H%M%S)"
  choose_type
  ensure_key
  ensure_firewall
  say "Creating $INSTANCE_TYPE VM '$name' in $REGION"
  ACTIVE_ID=$(aws ec2 run-instances \
    --image-id "$IMAGE" --instance-type "$INSTANCE_TYPE" --count 1 \
    --key-name "$KEY_NAME" --security-group-ids "$SG_ID" \
    --credit-specification CpuCredits=standard \
    --instance-initiated-shutdown-behavior stop \
    --metadata-options HttpTokens=required \
    --user-data "$USER_DATA" \
    --tag-specifications \
      "ResourceType=instance,Tags=[{Key=Name,Value=$name},{Key=CreatedBy,Value=$TAG}]" \
      "ResourceType=volume,Tags=[{Key=Name,Value=$name},{Key=CreatedBy,Value=$TAG}]" \
    --query 'Instances[0].InstanceId' --output text) || die "Could not create the VM."
}

start_vm() {
  local id="$1" state
  state=$(vm_state "$id") || die "Could not check $id."
  if [ "$state" = stopping ]; then
    say "$id is still stopping, waiting ..."
    aws ec2 wait instance-stopped --instance-ids "$id" || die "$id did not stop in time."
    state=stopped
  fi
  ACTIVE_ID="$id"
  if [ "$state" = stopped ]; then
    say "Starting $id"
    aws ec2 start-instances --instance-ids "$id" >/dev/null || die "Could not start $id."
  fi
}

# --- connecting -----------------------------------------------------------

connect() {
  local id="$1" ip code state answer try ready
  ensure_firewall

  while true; do
    say "Waiting for $id to run ..."
    aws ec2 wait instance-running --instance-ids "$id" || die "$id did not start."
    ip=$(aws ec2 describe-instances --instance-ids "$id" \
      --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
    [[ "$ip" =~ ^[0-9.]+$ ]] || die "$id has no public IP address."
    allow_my_ip || warn "Firewall not updated; the connection may fail."

    # Keepalives stop idle disconnects. About 10 minutes of dead network is
    # tolerated. HostKeyAlias: the IP changes on every start, the VM doesn't.
    local opts=(-F /dev/null -i "$KEY_FILE" -o IdentitiesOnly=yes
      -o "HostKeyAlias=$id" -o "UserKnownHostsFile=$KNOWN_HOSTS"
      -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10
      -o ServerAliveInterval=30 -o ServerAliveCountMax=20 -o TCPKeepAlive=no)

    say "Waiting for SSH on $ip ..."
    ready=""
    for try in {1..30}; do
      if ssh "${opts[@]}" -o BatchMode=yes "$SSH_USER@$ip" true </dev/null 2>/dev/null; then
        ready=1; break
      fi
      sleep 4
    done

    if [ -n "$ready" ]; then
      say "Connected. Type 'exit' to close SSH and stop the VM."
      ssh "${opts[@]}" "$SSH_USER@$ip"
      code=$?
      [ "$code" -ne 255 ] && return    # 255 = connection lost, not a normal exit
      state=$(vm_state "$id" 2>/dev/null)
      case "$state" in stopping|stopped|shutting-down|terminated) return ;; esac
      warn "The connection was lost."
    else
      warn "SSH did not answer. The last error was:"
      ssh "${opts[@]}" -o BatchMode=yes "$SSH_USER@$ip" true </dev/null
    fi

    answer=""
    read -r -t 60 -p "Reconnect? [y/N] (stops the VM in 60s) " answer || echo
    [[ "$answer" =~ ^[Yy] ]] || return
  done
}

# --- deleting -------------------------------------------------------------

# Ask which VM to delete and confirm. Adds deleted IDs to DELETED.
DELETED=" "
delete_vm() {
  local pick answer id label
  read -r -p "Delete which number? (Enter to cancel) " pick || return
  [ -n "$pick" ] || return
  if ! [[ "$pick" =~ ^[1-9][0-9]{0,2}$ ]] || [ "$pick" -gt "${#ids[@]}" ]; then
    warn "'$pick' is not in the list. Nothing was deleted."
    return
  fi
  id="${ids[$((pick - 1))]}"
  label="${labels[$((pick - 1))]}"
  warn "This permanently deletes $label ($id) and all files on its main disk."
  [[ "$label" == *running* ]] && warn "It is RUNNING: any open session will be cut off."
  read -r -p "Type 'delete' to confirm: " answer || answer=""
  if [ "$answer" != delete ]; then
    say "Cancelled. Nothing was deleted."
    return
  fi
  if aws ec2 terminate-instances --instance-ids "$id" >/dev/null; then
    DELETED+="$id "
    say "Deleting $id. AWS finishes this in the background within a few minutes."
  else
    warn "Could not delete $id."
  fi
}

# --- menu -----------------------------------------------------------------

main() {
  local cmd listing choice id state type name launched
  for cmd in aws ssh ssh-keygen curl; do
    command -v "$cmd" >/dev/null || die "'$cmd' is not installed."
  done
  command -v termux-wake-lock >/dev/null && termux-wake-lock

  while [ -z "$ACTIVE_ID" ]; do
    say "Looking for your VMs in $REGION ..."
    listing=$(aws ec2 describe-instances \
      --filters "Name=tag:CreatedBy,Values=$TAG" \
                "Name=instance-state-name,Values=pending,running,stopping,stopped" \
      --query 'Reservations[].Instances[].[InstanceId,State.Name,InstanceType,LaunchTime,Tags[?Key==`Name`]|[0].Value]' \
      --output text) || die "Could not list VMs. Check: aws sts get-caller-identity"

    local ids=() labels=()
    echo
    while IFS=$'\t' read -r id state type launched name; do
      # AWS can briefly keep listing a VM that was just deleted.
      [ -n "$id" ] && [[ "$DELETED" != *" $id "* ]] || continue
      ids+=("$id")
      labels+=("$name, $state")
      printf '  %d) %-22s %-9s %-9s %s\n' "${#ids[@]}" "$name" "$state" "$type" "$id"
    done <<< "$listing"

    if [ ${#ids[@]} -eq 0 ]; then
      if [ "$DELETED" != " " ]; then
        say "No VMs left. Run the script again to create a new one."
        exit 0
      fi
      say "No VMs yet, let's create your first one."
      create_vm
      break
    fi

    printf '  n) Create a new VM\n  d) Delete a VM\n  q) Quit\n\n'
    while true; do
      read -r -p "Connect to which one? [1] " choice || exit 0
      choice=${choice:-1}
      case "$choice" in
        q|Q) exit 0 ;;
        n|N) create_vm; break ;;
        d|D) delete_vm; break ;;      # then show the list again
      esac
      if [[ "$choice" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$choice" -le "${#ids[@]}" ]; then
        [ -f "$KEY_FILE" ] || die "SSH key $KEY_FILE is missing; you can't open this VM without it."
        start_vm "${ids[$((choice - 1))]}"
        break
      fi
      echo "Enter a number from the list, n, d or q."
    done
  done

  connect "$ACTIVE_ID"
}

main "$@"
