terraform {
  required_version = ">= 1.5.0"

  required_providers {
    libvirt = {
      source  = "dmacvicar/libvirt"
      version = "0.8.3"
    }
  }
}

provider "libvirt" {
  uri = "qemu:///system"
}

variable "ssh_public_key_path" {
  type        = string
  default     = "~/.ssh/accessdesk_ed25519.pub"
  description = "Публичный SSH-ключ для пользователя devops во всех ВМ"
}

locals {
  base_image_url = "https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-amd64.img"

  vms = {
    k3s-cp-01 = { vcpu = 2, memory = 2048 }
    k3s-w-01  = { vcpu = 2, memory = 1536 }
    k3s-w-02  = { vcpu = 2, memory = 1536 }
    data-01   = { vcpu = 1, memory = 1024 }
  }

  ssh_public_key = trimspace(file(pathexpand(var.ssh_public_key_path)))
}

resource "libvirt_volume" "ubuntu_base" {
  name   = "accessdesk-ubuntu-base.qcow2"
  pool   = "default"
  source = local.base_image_url
  format = "qcow2"
}

resource "libvirt_volume" "vm_root" {
  for_each = local.vms

  name           = "${each.key}-root.qcow2"
  pool           = "default"
  base_volume_id = libvirt_volume.ubuntu_base.id
  format         = "qcow2"
  size           = 10 * 1024 * 1024 * 1024
}

resource "libvirt_cloudinit_disk" "vm_init" {
  for_each = local.vms

  name = "${each.key}-cloudinit.iso"
  pool = "default"

  user_data = templatefile("${path.module}/cloud-init.yaml.tftpl", {
    hostname       = each.key
    ssh_public_key = local.ssh_public_key
  })

  meta_data = yamlencode({
    instance-id    = each.key
    local-hostname = each.key
  })
}

resource "libvirt_domain" "vm" {
  for_each = local.vms

  name      = each.key
  memory    = each.value.memory
  vcpu      = each.value.vcpu
  cloudinit = libvirt_cloudinit_disk.vm_init[each.key].id

  disk {
    volume_id = libvirt_volume.vm_root[each.key].id
  }

  network_interface {
    network_name   = "default"
    wait_for_lease = true
  }

  console {
    type        = "pty"
    target_type = "serial"
    target_port = "0"
  }

  graphics {
    type        = "spice"
    listen_type = "address"
    autoport    = true
  }
}

output "vm_ips" {
  value = {
    for name, domain in libvirt_domain.vm : name => domain.network_interface[0].addresses[0]
  }
}
