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
  }
}

build {
  sources = ["source.vmware-vmx.ubuntu"]


  provisioner "shell" {
    inline = ["echo 'Waiting for cloud-init'; while [ ! -f /var/lib/cloud/instance/boot-finished ]; do sleep 10; done; echo 'Done'"]
  }
}
