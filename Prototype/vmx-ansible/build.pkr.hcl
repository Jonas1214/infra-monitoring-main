# © Broadcom. All Rights Reserved.
# The term "Broadcom" refers to Broadcom Inc. and/or its subsidiaries.
# SPDX-License-Identifier: MPL-2.0

packer {
  required_version = ">= 1.7.0"
  required_plugins {
    vmware = {
      version = ">= 1.2.0"
      source  = "github.com/vmware/vmware"
    }
    ansible = {
      version = "~> 1"
      source  = "github.com/hashicorp/ansible"
    }
  }
}

build {
  sources = ["source.vmware-vmx.debian"]

  provisioner "shell" {
    execute_command = "echo '${var.ssh_password}' | sudo -S -E bash -eux '{{.Path}}'"
    inline = [
      "apt-get install -y open-vm-tools",
      "vmware-toolbox-cmd timesync disable",
      "sleep 1",
      "vmware-toolbox-cmd timesync enable",
      "sleep 5",
      "timedatectl set-local-rtc 0",
      "sleep 2",
      "echo '[timesync] Clock after fix:' $(date)",
      "systemctl stop unattended-upgrades || true",
      "systemctl disable unattended-upgrades || true",
      "apt-get remove -y unattended-upgrades || true",
      "apt-get update -qq",
      "apt-get install -y ansible"
    ]
  }

  provisioner "ansible-local" {
    command       = "/usr/bin/ansible-playbook"
    playbook_file = "./playbook.yml"
    role_paths = [
      "./roles/common",
      "./roles/application-host",
      "./roles/gitlab-runner",
      "./roles/gitlab-server",
      "./roles/monitoring-host",
    ]
    extra_arguments = [
      "--extra-vars",
      "\"vm_role=${var.vm_role} promtail_host_label=${var.promtail_host_label} gitlab_runner_ephemeral=${var.gitlab_runner_ephemeral} loki_ip=${var.loki_ip} ansible_become_password=${var.ssh_password} gitlab_ip=${var.gitlab_ip} gitlab_root_password=${var.gitlab_root_password} gitlab_runner_description=${var.gitlab_runner_description} alertmanager_gitlab_webhook_url=${var.alertmanager_gitlab_webhook_url} alertmanager_gitlab_auth_key=${var.alertmanager_gitlab_auth_key}\""
    ]
  }

  # Blank machine-id so each clone regenerates a unique one on first boot.
  # Without this, all clones share the same DHCP client identifier and receive
  # the same IP address from the DHCP server.
  provisioner "shell" {
    execute_command = "echo '${var.ssh_password}' | sudo -S -E bash -eux '{{.Path}}'"
    only            = ["vmware-vmx.debian"]
    inline = [
      "truncate -s 0 /etc/machine-id",
      "rm -f /var/lib/dbus/machine-id"
    ]
  }

  post-processor "shell-local" {
    command = "\"C:\\Program Files (x86)\\VMware\\VMware Workstation\\vmware.exe\" \"${path.cwd}\\builds\\${var.vm_name}\\${var.vm_name}.vmx\""
  }
}