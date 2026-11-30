#!/bin/bash

set -ex

cmd_hostname="$1"
if [[ -z "$cmd_hostname" ]]; then
	echo "Usage: $0 HOSTNAME REPO TAGPATTERN"
	exit 1
fi

cmd_repo="$2"
if [[ -z "$cmd_repo" ]]; then
	echo "Usage $0 HOSTNAME REPO TAGPATTERN"
	exit 2
fi

cmd_tags="$3"
if [[ -z "$cmd_tags" ]]; then
	echo "Usage $0 HOSTNAME REPO TAGPATTERN"
	exit 3
fi

# Optional overlays to be configured in /etc/cosmos/cosmos.conf. String split by ','.
IFS=',' read -r -a cmd_overlays <<<"$4"

# cloud-init runs with LANG='US-ASCII' which is likely to fail because of non-US-ASCII chars in the manifest
export LANG='en_US.UTF-8'

export DEBIAN_FRONTEND='noninteractive'

# Set the short name as the kernel hostname (what platform.node(), e.g. the
# fleetlock lock ID, reads) and in /etc/hostname, so it is the same before and
# after a reboot. The FQDN is provided by /etc/hosts (see below), which is what
# `hostname -f` uses.
short=$(echo "${cmd_hostname}" | awk -F. '{print $1}')
hostname "$short"
echo "$short" >/etc/hostname

apt-get -y update
# jq is needed below to find the host address. The hostname and /etc/hosts are
# set before the slow upgrade so the host has its FQDN as early as possible.
apt-get -y install jq || true

# If this cloud-config is set, it will interfere with our changes to /etc/hosts
# The configuration seems to move around between cloud-config versions
for file in /etc/cloud/cloud.cfg /etc/cloud/cloud.cfg.d/01_debian_cloud.cfg; do
	if [[ -f ${file} ]]; then
		sed -i 's/manage_etc_hosts: true/manage_etc_hosts: false/g' ${file}
	fi
done

# Remove potential $hostname.novalocal, added by cloud-init or Debian default
# from /etc/hosts. We add our own further down.
#
# From # https://www.debian.org/doc/manuals/debian-reference/ch05.en.html#_the_hostname_resolution:
# "For a system with a permanent IP address, that permanent IP address should
# be used here instead of 127.0.1.1."
sed -i.bak -e "/127\.0\.1\.1/d" /etc/hosts

vendor=$(lsb_release -is)
version=$(lsb_release -rs)
min_version=1337
host_ip=127.0.1.1
if [[ "${vendor}" = "Ubuntu" ]]; then
	min_version=20.04
elif [[ "${vendor}" = "Debian" ]]; then
	min_version=11
fi

# Only change behavior on modern OS where `ip -j` outputs a json predictuble
# enought to work with.
#
# Use `dpkg` to easier compare ubuntu versions.
if dpkg --compare-versions "${version}" "ge" "${min_version}"; then
	# When hostname pointed to loopback in /etc/hosts containers running on the
	# host tried to connect to the container itself instead of the host.
	host_ip=$(ip -j address show "$(ip -j route show default | jq -r '.[0].dev')" | jq -r .[0].addr_info[0].local)
fi
echo "${host_ip} ${cmd_hostname} ${short}" >>/etc/hosts

apt-get -y upgrade
for pkg in rsync git git-core wget gpg jq; do
	# script is running with "set -e", use "|| true" to allow packages to not
	# exist without stopping the script
	apt-get -y install $pkg || true
done
cosmos_deb=$(find ./ -maxdepth 1 -name 'cosmos_*.deb' | sort -V | tail -1)
dpkg -i "$cosmos_deb"

if [[ ! -d /var/cache/cosmos/repo ]]; then
	cosmos clone "$cmd_repo"
fi

# Set up cosmos models. They are in the order of most significant first, so we want
# <host> <group (if it exists)> <global>
# legacy_common is to be backwards compatible to before/without maestro
_host_type=$(echo "$cmd_hostname" | cut -d - -f 1)
legacy_common="${_host_type}-common"
if [[ ${#cmd_overlays[@]} -eq 0 ]]; then
	cmd_overlays=("$legacy_common")
fi
# $COSMOS_REPO should be handles as $PATH without expansion at this stage
# shellcheck disable=SC2016
models_array=('\$COSMOS_REPO/'"$cmd_hostname/")

for overlay in "${cmd_overlays[@]}"; do
	if [[ -d "/var/cache/cosmos/repo/${overlay}" ]]; then
		# shellcheck disable=SC2016
		models_array+=('\$COSMOS_REPO/'"${overlay}/")
	fi
done

# shellcheck disable=SC2016
models_array+=('\$COSMOS_REPO/global/')
models=$(
	IFS=:
	echo "${models_array[*]}"
)

echo "Configuring cosmos with the following models:"
echo "${models}"

perl -pi -e "s,#COSMOS_REPO_MODELS=.*,COSMOS_REPO_MODELS=\"${models}\"," /etc/cosmos/cosmos.conf
perl -pi -e "s,#COSMOS_UPDATE_VERIFY_GIT_TAG_PATTERN=.*,COSMOS_UPDATE_VERIFY_GIT_TAG_PATTERN=\"${cmd_tags}*\"," /etc/cosmos/cosmos.conf

env COSMOS_BASE=/var/cache/cosmos COSMOS_KEYS=/var/cache/cosmos/repo/global/overlay/etc/cosmos/keys /var/cache/cosmos/repo/global/post-tasks.d/015cosmos-trust

mkdir -p /var/cache/scriptherder

(
	date
	nohup cosmos -v update && nohup cosmos -v apply
	date
) 2>&1 | tee /var/log/cosmos.log

exit 0
