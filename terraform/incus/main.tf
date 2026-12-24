terraform {
  required_version = ">= 1.5.0"

  required_providers {
    incus = {
      source  = "lxc/incus"
      version = "~> 0.2"
    }
  }
}

provider "incus" {}

resource "incus_storage_pool" "default" {
  name   = "default"
  driver = "dir"
}

resource "incus_network" "incusbr0" {
  name = "incusbr0"
  type = "bridge"

  config = {
    "ipv4.address"     = "10.50.0.1/24"
    "ipv4.nat"         = "true"
    "ipv4.dhcp.ranges" = "10.50.0.10-10.50.0.199"
    "ipv6.address"     = "none"
  }
}

resource "incus_instance" "k8s_lxc" {
  name  = "k8s-lxc"
  image = "images:ubuntu/24.04"

  config = {
    "security.nesting"    = "true"
    "security.privileged" = "true"
    "raw.lxc"             = "lxc.apparmor.profile=unconfined"
  }

  device {
    name = "eth0"
    type = "nic"
    properties = {
      network                 = incus_network.incusbr0.name
      "security.mac_filtering"  = "false"
      "security.ipv4_filtering" = "false"
    }
  }

  device {
    name = "root"
    type = "disk"
    properties = {
      path = "/"
      pool = incus_storage_pool.default.name
    }
  }

  provisioner "local-exec" {
    command = <<-EOT
      set -e
      incus exec ${self.name} -- bash -c 'mknod /dev/kmsg c 1 11 2>/dev/null || true'
      incus exec ${self.name} -- bash -c 'echo "mknod /dev/kmsg c 1 11 2>/dev/null || true" >> /etc/rc.local && chmod +x /etc/rc.local'
      incus exec ${self.name} -- bash -c 'curl -sfL https://get.k3s.io | sh -s - --disable servicelb --write-kubeconfig-mode 644'

      mkdir -p ~/.kube
      K8S_IP=$(incus list ${self.name} -c 4 -f csv | awk '{print $1}')
      incus file pull ${self.name}/etc/rancher/k3s/k3s.yaml ~/.kube/config
      sed -i "s/127.0.0.1/$${K8S_IP}/g" ~/.kube/config
      chmod 600 ~/.kube/config
    EOT
  }
}

output "k8s_lxc_ipv4" {
  value = incus_instance.k8s_lxc.ipv4_address
}