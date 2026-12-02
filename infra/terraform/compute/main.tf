terraform {
  required_providers {
    libvirt = {
      source  = "dmacvicar/libvirt"
      version = "~> 0.9.8"
    }
  }
}

resource "libvirt_domain" "node" {
  count = var.vm_count

  name        = "${var.name}-${format("%02d", count.index + 1)}"
  memory      = var.memory_mb[count.index]
  memory_unit = "MiB"
  vcpu        = var.vcpu
  type        = "kvm"
  running     = true
  autostart   = true

  cpu = {
    mode = "host-passthrough"
  }

  os = {
    type            = "hvm"
    type_machine    = "q35"
    firmware        = "efi"
    loader          = "/usr/share/OVMF/OVMF_CODE_4M.fd"
    loader_type     = "pflash"
    loader_format   = "raw"
    loader_readonly = "yes"
    nv_ram = {
      nv_ram          = "/var/lib/libvirt/qemu/nvram/${var.name}-${format("%02d", count.index + 1)}_VARS.fd"
      template        = "/usr/share/OVMF/OVMF_VARS_4M.fd"
      template_format = "raw"
      format          = "raw"
    }

    firmware_info = {
      features = [
        { enabled = "no", name = "enrolled-keys" },
        { enabled = "no", name = "secure-boot" },
      ]
    }

    # boot_devices = [{
    #   dev = "hd"
    # }]
  }

  features = {
    acpi = true
  }

  devices = {
    # Disque OS
    disks = [
      {
        # Driver explicite obligatoire pour qcow2 !
        # cache=none + io=native: bypass the host page cache (the guest already
        # caches), avoiding double-buffering on the NVMe and host memory bloat.
        # discard/detect_zeroes=unmap: fstrim inside the guest shrinks the qcow2.
        driver = {
          name         = "qemu"
          type         = "qcow2"
          cache        = "none"
          io           = "native"
          discard      = "unmap"
          detect_zeros = "unmap"
        }
        source = {
          volume = {
            pool   = var.pool_name
            volume = var.volume_name[count.index]
          }
        }
        target = {
          dev = "vda"
          bus = "virtio"
        }
      },
      # Disque Cloud-Init (CDROM)
      {
        device = "cdrom"
        driver = {
          name = "qemu"
          type = "raw"
        }
        source = {
          volume = {
            pool   = var.pool_name
            volume = var.volume_cloudinit_name[count.index]
          }
        }
        target = {
          dev = "sda"
          bus = "sata"
        }
      }
    ]

    # Interface réseau
    interfaces = [
      {
        type  = "network"
        model = { type = "virtio" }
        source = {
          network = { network = var.network_name }
        }
      }
    ]

    # Virtio balloon with free page reporting: pages the guest frees are
    # returned to the host instead of staying pinned to the VM, so idle
    # nodes stop holding RAM the laptop needs. Stats feed virsh dommemstat.
    mem_balloon = {
      model               = "virtio"
      free_page_reporting = "on"
      stats = {
        period = 10
      }
    }

    # Console série (indispensable pour debug)
    serials = [
      {
        type = "pty"
        target = {
          port = 0
          type = "isa-serial"
        }
      }
    ]

    # Support graphique (optionnel, pour virt-manager)
    graphics = [
      {
        spice = {
          autoport = "yes"
        }
      }
    ]
  }
}