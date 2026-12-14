#!/usr/bin/env bash
# Is this machine's clock close to AWS's? AWS rejects any request signed with
# a time more than 5 minutes off ("Signature expired"). VirtualBox VMs can fall
# behind (it happened mid-drill, after a 13-minute apply): check before starting.
#
#   bash scripts/check-clock.sh      # exit 1 if more than 60 s off
set -euo pipefail

# Any AWS endpoint answers with its current time in the HTTP Date header.
aws_date=$(curl -sI https://sts.amazonaws.com | grep -i '^date:' | cut -d' ' -f2- | tr -d '\r')
skew=$(($(date +%s) - $(date -d "$aws_date" +%s)))
if [ "${skew#-}" -gt 60 ]; then
  echo "ERROR: this machine's clock is ${skew}s off AWS's time (negative = behind)." >&2
  echo "Fix: sudo chronyc makestep   (and see 'makestep' in /etc/chrony/chrony.conf)" >&2
  exit 1
fi
echo "Clock OK (${skew}s off AWS)."
