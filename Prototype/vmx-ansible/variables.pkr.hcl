# © Broadcom. All Rights Reserved.
# The term "Broadcom" refers to Broadcom Inc. and/or its subsidiaries.
# SPDX-License-Identifier: MPL-2.0

variable "vm_name" {
  description = "The name of the virtual machine."
  type        = string
}

variable "headless" {
  description = "Option to run the virtual machine without the hypervisor GUI console."
  type        = bool
  default     = false
}

variable "ssh_username" {
  description = "The username for connecting to the virtual machine."
  type        = string
  default     = "packer"
}

variable "ssh_password" {
  description = "The password for connecting to the virtual machine."
  type        = string
  default     = "packer"
  sensitive   = true
}

variable "ssh_timeout" {
  description = "The maximum time to wait for SSH to become available on the guest operating system."
  type        = string
  default     = "20m"
}

variable "source_path" {
  description = "The path to the source VMX, OVF, or OVA file to clone."
  type        = string
}

variable "guest_os_type" {
  description = "The guest operating system type identifier for the virtual machine."
  type        = string
  default     = "debian-64"
}

variable "version" {
  description = "The virtual machine hardware version. Only used when cloning from OVF/OVA. Default is 21. Minimum is 19."
  type        = number
  default     = 21
}

variable "linked" {
  description = "Create a linked clone instead of a full clone."
  type        = bool
  default     = false
}

variable "vmx_data" {
  description = "The additional data to add to the virtual machine configuration file."
  type        = map(string)
  default     = {}
}

variable "skip_compaction" {
  description = "Option to skip disk compaction after provisioning."
  type        = bool
  default     = false
}

variable "output_directory" {
  description = "The output directory for the virtual machine."
  type        = string
  default     = null
}

variable "vm_role" {
  description = "The Ansible role to apply to this VM."
  type        = string
}

variable "promtail_host_label" {
  description = "Label written to Loki as 'host'. Defaults to vm_role when empty."
  type        = string
  default     = ""
}

variable "gitlab_runner_ephemeral" {
  description = "When true, skips build-time runner registration and installs a first-boot service that registers a unique runner on every VM power-on."
  type        = string
  default     = "false"
}

variable "loki_ip" {
  description = "The IP address of the Loki/monitoring host for Promtail."
  type        = string
  default     = ""
}

variable "gitlab_ip" {
  type    = string
  default = ""
}

variable "gitlab_root_password" {
  type      = string
  default   = ""
  sensitive = true
}

variable "gitlab_runner_description" {
  description = "The description shown for this runner in the GitLab UI."
  type        = string
  default     = "ansible-registered-runner"
}

variable "alertmanager_gitlab_webhook_url" {
  description = "GitLab HTTP Alerts webhook URL (project → Monitor → Alerts → Prometheus integration)."
  type        = string
  default     = ""
}

variable "alertmanager_gitlab_auth_key" {
  description = "Authorization key for the GitLab HTTP Alerts webhook (sent as Bearer token)."
  type        = string
  default     = ""
  sensitive   = true
}

