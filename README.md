Lab GitOps: k3s + MetalLB + CoreDNS + ArgoCD no Incus (WSL2)

Guia completo para subir um ambiente Kubernetes (k3s) pronto para GitOps rodando dentro de um container Incus no Ubuntu WSL2, com MetalLB, DNS interno (CoreDNS), acesso direto pelo Windows e ArgoCD.

1. Arquitetura e Rede

Host: Windows + Ubuntu WSL2

Virtualização: Incus (bridge incusbr0)

Sub-rede: 10.50.0.0/24

Range DHCP (Incus): 10.50.0.10 – 10.50.0.199

Pool MetalLB (L2): 10.50.0.200 – 10.50.0.250

10.50.0.200 — Traefik (Ingress padrão do k3s)

10.50.0.201 — ArgoCD (argocd.lab.internal)

10.50.0.250 — CoreDNS interno (lab-dns para *.lab.internal)

Estrutura do Repositório

gitops-lab/
├── README.md
├── bootstrap/                  # Ponto de entrada (App of Apps)
│   └── root-app.yaml
├── infrastructure/             # Recursos base do cluster
│   ├── metallb/
│   │   ├── kustomization.yaml
│   │   └── ip-pool.yaml        # IPAddressPool (10.50.0.200-250) e L2Advertisement
│   └── lab-dns/
│       ├── kustomization.yaml
│       └── coredns.yaml        # ConfigMap, Deployment e Service do lab-dns
└── apps/                       # Aplicações e workloads
    ├── argocd-apps/            # Definições Application do ArgoCD
    │   ├── argocd.yaml         # Autogestão do ArgoCD
    │   ├── lab-dns.yaml
    │   └── metallb-config.yaml
    └── hello-app/              # Exemplo de workload


2. Instalar e Inicializar o Incus (Ubuntu WSL2)

sudo apt update
sudo apt install -y incus curl
sudo usermod -aG incus-admin $USER
newgrp incus-admin


Inicialize o Incus com a bridge incusbr0 em 10.50.0.0/24:

cat <<EOF | incus admin init --preseed
networks:
  - name: incusbr0
    type: bridge
    config:
      ipv4.address: 10.50.0.1/24
      ipv4.nat: "true"
      ipv4.dhcp.ranges: 10.50.0.10-10.50.0.199
      ipv6.address: none
storage_pools:
  - name: default
    driver: dir
profiles:
  - name: default
    devices:
      eth0:
        name: eth0
        network: incusbr0
        type: nic
      root:
        path: /
        pool: default
        type: disk
EOF


Verifique:

incus network show incusbr0


3. Criar o Container k8s-lxc

Crie o container com nesting habilitado e filtros de IP/MAC desativados (necessário para o MetalLB anunciar IPs via ARP/L2):

incus launch images:ubuntu/24.04 k8s-lxc \
  -c security.nesting=true \
  -c security.privileged=true \
  -c raw.lxc="lxc.apparmor.profile=unconfined"

incus config device override k8s-lxc eth0 \
  security.mac_filtering=false \
  security.ipv4_filtering=false


Garanta o /dev/kmsg e reinicie:

incus exec k8s-lxc -- bash -c 'echo "mknod /dev/kmsg c 1 11 2>/dev/null || true" >> /etc/rc.local && chmod +x /etc/rc.local'
incus restart k8s-lxc
incus list k8s-lxc


4. Instalar o k3s e o Helm

Instale o k3s desabilitando o servicelb padrão (Klipper) para que o MetalLB assuma os serviços LoadBalancer:

incus exec k8s-lxc -- bash -c 'curl -sfL https://get.k3s.io | sh -s - --disable servicelb --write-kubeconfig-mode 644'


Copie o kubeconfig para o Ubuntu WSL2:

mkdir -p ~/.kube
K8S_IP=$(incus list k8s-lxc -c 4 -f csv | awk '{print $1}')
incus file pull k8s-lxc/etc/rancher/k3s/k3s.yaml ~/.kube/config
sed -i "s/127.0.0.1/${K8S_IP}/g" ~/.kube/config
chmod 600 ~/.kube/config

kubectl get nodes


Instale o Helm 3:

curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
helm version


5. Instalar o MetalLB (10.50.0.200-10.50.0.250)

helm repo add metallb https://metallb.github.io/metallb
helm repo update
helm upgrade --install metallb metallb/metallb \
  --namespace metallb-system \
  --create-namespace \
  --wait


Aplique o pool de IPs e o anúncio L2:

cat <<EOF | kubectl apply -f -
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: incus-pool
  namespace: metallb-system
spec:
  addresses:
    - 10.50.0.200-10.50.0.250
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: incus-l2
  namespace: metallb-system
spec:
  ipAddressPools:
    - incus-pool
EOF


Verifique se o Traefik saiu de <pending> e recebeu 10.50.0.200:

kubectl get svc -n kube-system traefik


6. Subir o CoreDNS Interno (lab-dns em 10.50.0.250)

cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: lab-dns-config
  namespace: kube-system
data:
  Corefile: |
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
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: lab-dns
  namespace: kube-system
spec:
  replicas: 1
  selector:
    matchLabels:
      app: lab-dns
  template:
    metadata:
      labels:
        app: lab-dns
    spec:
      containers:
        - name: coredns
          image: coredns/coredns:1.11.3
          args: [ "-conf", "/etc/coredns/Corefile" ]
          volumeMounts:
            - name: config-volume
              mountPath: /etc/coredns
          ports:
            - containerPort: 53
              protocol: UDP
            - containerPort: 53
              protocol: TCP
      volumes:
        - name: config-volume
          configMap:
            name: lab-dns-config
---
apiVersion: v1
kind: Service
metadata:
  name: lab-dns
  namespace: kube-system
  annotations:
    metallb.universe.tf/loadBalancerIPs: 10.50.0.250
spec:
  type: LoadBalancer
  selector:
    app: lab-dns
  ports:
    - name: dns-udp
      port: 53
      targetPort: 53
      protocol: UDP
    - name: dns-tcp
      port: 53
      targetPort: 53
      protocol: TCP
EOF


Verifique:

kubectl get svc -n kube-system lab-dns


7. Configurar Rota e DNS no Windows

Execute no PowerShell como Administrador:

$wslIp = (wsl -d Ubuntu -e sh -c "hostname -I").Trim().Split(" ")[0]
route delete 10.50.0.0 2>$null
route add 10.50.0.0 mask 255.255.255.0 $wslIp

Get-DnsClientNrptRule | Where-Object {$_.Namespace -eq ".lab.internal"} | Remove-DnsClientNrptRule -Force
Add-DnsClientNrptRule -Namespace ".lab.internal" -NameServers "10.50.0.250"


Automação da Rota após Reboot (Opcional)

Como o IP do WSL2 muda a cada reinicialização do Windows, crie o script C:\scripts\wsl-incus-route.ps1 e agende no Task Scheduler:

New-Item -ItemType Directory -Force -Path "C:\scripts" | Out-Null

@'
$ErrorActionPreference = "SilentlyContinue"
$wslIp = $null
for ($i = 0; $i -lt 10; $i++) {
    $raw = wsl -d Ubuntu -e sh -c "hostname -I"
    if ($raw) {
        $wslIp = ($raw.Trim().Split(" ") | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' })[0]
        if ($wslIp) { break }
    }
    Start-Sleep -Seconds 2
}

if ($wslIp) {
    route delete 10.50.0.0 | Out-Null
    route add 10.50.0.0 mask 255.255.255.0 $wslIp | Out-Null
}
'@ | Set-Content -Path "C:\scripts\wsl-incus-route.ps1" -Encoding UTF8

$action = New-ScheduledTaskAction -Execute "powershell.exe" `
  -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\scripts\wsl-incus-route.ps1"
$trigger = New-ScheduledTaskTrigger -AtLogOn
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest

Register-ScheduledTask -TaskName "WSL-Incus-Route" `
  -Action $action -Trigger $trigger -Principal $principal -Force


Teste a resolução DNS:

Resolve-DnsName argocd.lab.internal -Type A


8. Instalar o ArgoCD (10.50.0.201)

helm repo add argo https://argoproj.github.io/argo-helm
helm repo update

helm upgrade --install argocd argo/argo-cd \
  --namespace argocd \
  --create-namespace \
  --set server.service.type=LoadBalancer \
  --set-string 'server.service.annotations.metallb\.universe\.tf/loadBalancerIPs=10.50.0.201' \
  --wait


Obtenha a senha inicial do usuário admin:

kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath="{.data.password}" | base64 -d; echo


Acesse https://argocd.lab.internal no navegador do Windows.

9. Bootstrap GitOps (App of Apps)

Faça commit e push das pastas bootstrap/, infrastructure/ e apps/ para o seu repositório no GitHub (para repositórios privados, cadastre uma Deploy Key SSH somente leitura no GitHub e adicione a chave privada em Settings → Repositories no ArgoCD).

Aplique o ponto de entrada uma única vez:

kubectl apply -f bootstrap/root-app.yaml


O root-app passará a monitorar apps/argocd-apps/ e gerenciará o metallb-config, o lab-dns, o próprio argocd e suas futuras aplicações.