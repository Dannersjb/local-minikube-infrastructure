locals {
  nodes = {
    control-plane = {
      memory = 4096
      vcpu   = 2
      disk   = 15
      mac    = "52:54:00:10:00:10"
      ip     = "192.168.122.225"
    }
    worker-1 = {
      memory = 2048
      vcpu   = 2
      disk   = 10
      mac    = "52:54:00:10:00:21"
      ip     = "192.168.122.244"
    }
    worker-2 = {
      memory = 2048
      vcpu   = 2
      disk   = 10
      mac    = "52:54:00:10:00:22"
      ip     = "192.168.122.243"
    }
  }

  ubuntu_image_url = "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
}

# Reserve a fixed IP for each VM in libvirt's "default" network, keyed by its
# MAC, so a rebuilt VM gets the same address. kubeadm bakes node IPs into the
# cluster's certificates, so they must not change once the cluster exists.
resource "terraform_data" "dhcp_reservation" {
  for_each = local.nodes

  input = {
    xml = "<host mac='${each.value.mac}' name='${each.key}' ip='${each.value.ip}'/>"
  }

  # Replace any existing entry for this MAC, then add ours.
  provisioner "local-exec" {
    command = <<-EOT
      virsh -c qemu:///system net-update default delete ip-dhcp-host "${self.input.xml}" --live --config >/dev/null 2>&1 || true
      virsh -c qemu:///system net-update default add ip-dhcp-host "${self.input.xml}" --live --config
    EOT
  }

  provisioner "local-exec" {
    when    = destroy
    command = "virsh -c qemu:///system net-update default delete ip-dhcp-host \"${self.input.xml}\" --live --config || true"
  }
}

# Ubuntu cloud image, downloaded once and shared as a read-only base.
resource "libvirt_volume" "ubuntu_base" {
  name = "ubuntu-noble-base.qcow2"
  pool = "default"

  target = {
    format = {
      type = "qcow2"
    }
  }

  create = {
    content = {
      url = local.ubuntu_image_url
    }
  }
}

# One copy-on-write disk per VM, layered on the base image. Importing from a
# URL ignores capacity, so the disk size is set here instead; cloud-init then
# grows the root partition to fill it on first boot.
resource "libvirt_volume" "node_disk" {
  for_each = local.nodes

  name = "${each.key}.qcow2"
  pool = "default"

  capacity      = each.value.disk
  capacity_unit = "GiB"

  target = {
    format = {
      type = "qcow2"
    }
  }

  backing_store = {
    path = libvirt_volume.ubuntu_base.path
    format = {
      type = "qcow2"
    }
  }
}

# Cloud-init configuration for each VM.
resource "libvirt_cloudinit_disk" "node_init" {
  for_each = local.nodes

  name = "${each.key}-cloudinit"

  meta_data = yamlencode({
    instance-id    = each.key
    local-hostname = each.key
  })

  user_data = templatefile("${path.module}/cloud-init.yaml.tftpl", {
    hostname       = each.key
    ssh_public_key = trimspace(file(pathexpand(var.ssh_public_key_path)))
  })
}

# Store each cloud-init ISO in libvirt.
resource "libvirt_volume" "node_init_iso" {
  for_each = local.nodes

  name = "${each.key}-cloudinit.iso"
  pool = "default"

  create = {
    content = {
      url = libvirt_cloudinit_disk.node_init[each.key].path
    }
  }

  depends_on = [libvirt_cloudinit_disk.node_init]
}

# Three Ubuntu VMs.
resource "libvirt_domain" "node" {
  for_each = local.nodes

  depends_on = [terraform_data.dhcp_reservation]

  name        = each.key
  type        = "kvm"
  memory      = each.value.memory
  memory_unit = "MiB"
  vcpu        = each.value.vcpu
  running     = true

  os = {
    type         = "hvm"
    type_arch    = "x86_64"
    type_machine = "q35"

    boot_devices = [
      { dev = "hd" }
    ]
  }

  # Without ACPI the q35 guest can't enumerate PCIe root ports, so the
  # virtio disk and NIC are invisible and boot stalls in initramfs.
  features = {
    acpi = true
    apic = {}
  }

  # Expose the host CPU (the default qemu64 model is slow and limited).
  cpu = {
    mode = "host-passthrough"
  }

  devices = {
    disks = [
      {
        driver = {
          name = "qemu"
          type = "qcow2"
        }
        source = {
          volume = {
            pool   = "default"
            volume = libvirt_volume.node_disk[each.key].name
          }
        }
        target = {
          dev = "vda"
          bus = "virtio"
        }
      },
      {
        device = "cdrom"
        source = {
          volume = {
            pool   = "default"
            volume = libvirt_volume.node_init_iso[each.key].name
          }
        }
        target = {
          dev = "sdb"
          bus = "sata"
        }
      }
    ]

    interfaces = [
      {
        type = "network"
        # Fixed MAC so the guest's network config keeps matching if the
        # VM is recreated while its disk is kept.
        mac = {
          address = each.value.mac
        }
        source = {
          network = {
            network = "default"
          }
        }
        model = {
          type = "virtio"
        }
      }
    ]

    consoles = [
      {
        type = "pty"
        target = {
          type = "serial"
          port = 0
        }
      }
    ]
  }
}