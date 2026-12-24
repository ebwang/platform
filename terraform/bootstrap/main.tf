terraform {
  required_version = ">= 1.5.0"

  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.15"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.33"
    }
  }
}

provider "helm" {
  kubernetes {
    config_path = "~/.kube/config"
  }
}

provider "kubernetes" {
  config_path = "~/.kube/config"
}

# 1. MetalLB via Helm
resource "helm_release" "metallb" {
  name             = "metallb"
  repository       = "https://metallb.github.io/metallb"
  chart            = "metallb"
  namespace        = "metallb-system"
  create_namespace = true
  wait             = true
}

# 2. Pool de IPs e L2Advertisement do MetalLB
resource "kubernetes_manifest" "metallb_pool" {
  depends_on = [helm_release.metallb]

  manifest = {
    apiVersion = "metallb.io/v1beta1"
    kind       = "IPAddressPool"
    metadata = {
      name      = "incus-pool"
      namespace = "metallb-system"
    }
    spec = {
      addresses = ["10.50.0.200-10.50.0.250"]
    }
  }
}

resource "kubernetes_manifest" "metallb_l2" {
  depends_on = [kubernetes_manifest.metallb_pool]

  manifest = {
    apiVersion = "metallb.io/v1beta1"
    kind       = "L2Advertisement"
    metadata = {
      name      = "incus-l2"
      namespace = "metallb-system"
    }
    spec = {
      ipAddressPools = ["incus-pool"]
    }
  }
}

# 3. CoreDNS customizado (lab-dns em 10.50.0.250)
resource "kubernetes_config_map" "lab_dns_config" {
  metadata {
    name      = "lab-dns-config"
    namespace = "kube-system"
  }

  data = {
    Corefile = <<-EOT
      lab.internal:53 {
          errors
          log
          hosts {
              10.50.0.201 argocd.lab.internal
              10.50.0.200 traefik.lab.internal
          }
      }
      .:53 {
          forward . 8.8.8.8 1.1.1.1
          cache 30
      }
    EOT
  }
}

resource "kubernetes_deployment" "lab_dns" {
  metadata {
    name      = "lab-dns"
    namespace = "kube-system"
  }

  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "lab-dns"
      }
    }
    template {
      metadata {
        labels = {
          app = "lab-dns"
        }
      }
      spec {
        container {
          name  = "coredns"
          image = "coredns/coredns:1.11.3"
          args  = ["-conf", "/etc/coredns/Corefile"]

          port {
            container_port = 53
            protocol       = "UDP"
          }
          port {
            container_port = 53
            protocol       = "TCP"
          }

          volume_mount {
            name       = "config-volume"
            mount_path = "/etc/coredns"
          }
        }
        volume {
          name = "config-volume"
          config_map {
            name = kubernetes_config_map.lab_dns_config.metadata[0].name
          }
        }
      }
    }
  }
}

resource "kubernetes_service" "lab_dns" {
  depends_on = [kubernetes_manifest.metallb_l2]

  metadata {
    name      = "lab-dns"
    namespace = "kube-system"
    annotations = {
      "metallb.universe.tf/loadBalancerIPs" = "10.50.0.250"
    }
  }

  spec {
    type = "LoadBalancer"
    selector = {
      app = "lab-dns"
    }
    port {
      name        = "dns-udp"
      port        = 53
      target_port = 53
      protocol    = "UDP"
    }
    port {
      name        = "dns-tcp"
      port        = 53
      target_port = 53
      protocol    = "TCP"
    }
  }
}

# 4. ArgoCD fixado em 10.50.0.201
resource "helm_release" "argocd" {
  depends_on = [kubernetes_manifest.metallb_l2]

  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  namespace        = "argocd"
  create_namespace = true
  wait             = true

  set {
    name  = "server.service.type"
    value = "LoadBalancer"
  }

  set_string {
    name  = "server.service.annotations.metallb\\.universe\\.tf/loadBalancerIPs"
    value = "10.50.0.201"
  }
}