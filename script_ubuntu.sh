#!/bin/bash
export KUBECONFIG=/home/ubuntu/.kube/config
trap 'echo "Xiiiii, erro na linha $LINENO"; exit 1' ERR

install_flannel() {
  if ! kubectl get daemonset -n kube-flannel kube-flannel-ds &>/dev/null; then
    echo "Instalando Flannel CNI..."
    kubectl apply -f https://raw.githubusercontent.com/flannel-io/flannel/master/Documentation/kube-flannel.yml
    
    # Wait for the namespace and daemonset to be created
    echo "Aguardando namespace e DaemonSet do Flannel serem criados..."
    for i in {1..60}; do
      if kubectl get daemonset -n kube-flannel kube-flannel-ds &>/dev/null; then
        echo "DaemonSet do Flannel criado com sucesso."
        break
      fi
      echo "Tentativa $i/60: Aguardando DaemonSet ser criado..."
      sleep 5
    done
    
    # Check if daemonset was created
    if ! kubectl get daemonset -n kube-flannel kube-flannel-ds &>/dev/null; then
      echo "Erro: DaemonSet do Flannel não foi criado. Verificando recursos..."
      kubectl get all -n kube-flannel
      exit 1
    fi
    
    # Wait for flannel pods to be scheduled (not necessarily ready yet)
    echo "Aguardando pods do Flannel serem agendados..."
    for i in {1..60}; do
      FLANNEL_PODS=$(kubectl get pods -n kube-flannel -l app=flannel --no-headers 2>/dev/null | wc -l)
      if [ "$FLANNEL_PODS" -gt 0 ]; then
        echo "Pods do Flannel foram agendados."
        break
      fi
      echo "Tentativa $i/60: Aguardando pods serem agendados..."
      kubectl get pods -n kube-flannel 2>/dev/null || echo "Namespace ainda não acessível"
      sleep 10
    done
    
    # Now wait for at least one flannel pod to be running and ready
    echo "Aguardando pelo menos um pod do Flannel ficar pronto..."
    for i in {1..60}; do
      READY_PODS=$(kubectl get pods -n kube-flannel -l app=flannel --field-selector=status.phase=Running --no-headers 2>/dev/null | grep -c " 1/1 " || echo "0")
      if [ "$READY_PODS" -gt 0 ]; then
        echo "Flannel pod está pronto e funcionando."
        break
      fi
      echo "Tentativa $i/60: Aguardando pods ficarem prontos..."
      kubectl get pods -n kube-flannel -l app=flannel 2>/dev/null || echo "Pods ainda não disponíveis"
      sleep 10
    done
    
    # Final verification
    echo "Verificação final do Flannel..."
    kubectl get nodes -o wide
    kubectl get pods -n kube-flannel
    kubectl get daemonset -n kube-flannel
    
    # Check if network is working
    READY_PODS=$(kubectl get pods -n kube-flannel -l app=flannel --field-selector=status.phase=Running --no-headers 2>/dev/null | grep -c " 1/1 " || echo "0")
    if [ "$READY_PODS" -gt 0 ]; then
      echo "Flannel instalado com sucesso."
    else
      echo "Aviso: Flannel foi instalado mas pode ainda estar inicializando."
    fi
  else
    echo "Flannel já está instalado."
  fi
}

install_metrics_server() {
  if ! kubectl get deployment metrics-server -n kube-system &>/dev/null; then
    kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
    sleep 10
  fi
  if ! kubectl -n kube-system get deployment metrics-server -o yaml | grep -q "secure-port=4443"; then
    kubectl patch deployment metrics-server -n kube-system --type='json' -p='[
        {
            "op": "add",
            "path": "/spec/template/spec/hostNetwork",
            "value": true
        },
        {
            "op": "replace",
            "path": "/spec/template/spec/containers/0/args",
            "value": [
                "--cert-dir=/tmp",
                "--secure-port=4443",
                "--kubelet-insecure-tls",
                "--kubelet-preferred-address-types=InternalIP,ExternalIP,Hostname",
                "--kubelet-use-node-status-port",
                "--metric-resolution=15s"
            ]
        },
        {
            "op": "replace",
            "path": "/spec/template/spec/containers/0/ports/0/containerPort",
            "value": 4443
        }
    ]'
  fi
}
install_ingress() {
  if ! helm status ingress-nginx -n ingress-nginx &>/dev/null; then
    echo "Instalando ingress-nginx..."
    helm upgrade --install ingress-nginx ingress-nginx \
      --repo https://kubernetes.github.io/ingress-nginx \
      --namespace ingress-nginx --create-namespace \
      --set controller.hostNetwork=true \
      --set controller.dnsPolicy=ClusterFirstWithHostNet \
      --set controller.service.type=NodePort \
      --set controller.service.nodePorts.http=30080 \
      --set controller.service.nodePorts.https=30443 \
      --set controller.admissionWebhooks.enabled=false \
      --set controller.metrics.enabled=true \
      --set-string controller.podAnnotations."prometheus\.io/scrape"="true" \
      --set-string controller.podAnnotations."prometheus\.io/port"="10254" \
      --set controller.extraArgs.metrics-per-host=false
    sleep 15
    if kubectl get validatingwebhookconfigurations.admissionregistration.k8s.io ingress-nginx-admission &>/dev/null; then
      kubectl delete validatingwebhookconfigurations.admissionregistration.k8s.io ingress-nginx-admission
    fi
    echo "ingress-nginx instalado com sucesso."
  fi
  kubectl apply -n ingress-nginx --validate=false -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: ingress-nginx-health
  namespace: ingress-nginx
spec:
  selector:
    app.kubernetes.io/name: ingress-nginx
    app.kubernetes.io/component: controller
  ports:
    - name: healthz
      port: 10254
      targetPort: 10254
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: ingress-nginx-healthz
  namespace: ingress-nginx
spec:
  ingressClassName: nginx
  rules:
  - http:
      paths:
      - path: /healthz
        pathType: Exact
        backend:
          service:
            name: ingress-nginx-health
            port:
              number: 10254
EOF
}
install_dashboard() {
  helm repo add kubernetes-dashboard https://kubernetes.github.io/dashboard/ &>/dev/null || true
  if ! helm status kubernetes-dashboard -n kubernetes-dashboard &>/dev/null; then
    echo "Instalando Kubernetes Dashboard..."
    helm upgrade --install kubernetes-dashboard kubernetes-dashboard/kubernetes-dashboard \
      --create-namespace --namespace kubernetes-dashboard
  fi
  pkill -f "kubectl -n kubernetes-dashboard port-forward" || true
  nohup kubectl -n kubernetes-dashboard port-forward svc/kubernetes-dashboard-kong-proxy 8443:443 >/dev/null 2>&1 &
  sleep 30
  echo "Kubernetes Dashboard disponível em https://<IP_DO_SEU_NO_CONTROL_PLANE>:8443"
}
install_prometheus_and_grafana() {
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
  helm repo update
  if ! kubectl get namespace monitoring &>/dev/null; then
    echo "Criando namespace monitoring..."
    kubectl create namespace monitoring
  fi
  if ! helm status prometheus -n monitoring &>/dev/null; then
    helm upgrade --install prometheus prometheus-community/kube-prometheus-stack \
      --namespace monitoring \
      --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
      --set prometheus.prometheusSpec.podMonitorSelectorNilUsesHelmValues=false \
      --set prometheus.prometheusSpec.routePrefix="/prometheus" \
      --set prometheus.prometheusSpec.externalUrl="/prometheus" \
      --set grafana.grafana\\.ini.server.root_url="/grafana/" \
      --set grafana.grafana\\.ini.server.serve_from_sub_path=true
    kubectl -n monitoring rollout restart deployment prometheus-grafana
    sleep 15
    kubectl apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: prometheus-ingress
  namespace: monitoring
spec:
  ingressClassName: nginx
  rules:
  - http:
      paths:
      - path: /prometheus
        pathType: Prefix
        backend:
          service:
            name: prometheus-kube-prometheus-prometheus
            port:
              number: 9090
EOF
    kubectl apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: grafana-ingress
  namespace: monitoring
spec:
  ingressClassName: nginx
  rules:
  - http:
      paths:
      - path: /grafana
        pathType: Prefix
        backend:
          service:
            name: prometheus-grafana
            port:
              number: 80
EOF
    sleep 30
    echo "Prometheus e Grafana instalados com sucesso."
  fi
  helm upgrade ingress-nginx ingress-nginx \
  --repo https://kubernetes.github.io/ingress-nginx \
  --namespace ingress-nginx \
  --reuse-values \
  --set controller.metrics.serviceMonitor.enabled=true
  sleep 10
  if kubectl get validatingwebhookconfigurations.admissionregistration.k8s.io ingress-nginx-admission &>/dev/null; then
    kubectl delete validatingwebhookconfigurations.admissionregistration.k8s.io ingress-nginx-admission
  fi
}
configure_kotlin_client() {
  sudo chown -R ubuntu:ubuntu /home/ubuntu/cluster-commands
  echo "Aplicando RBAC para kotlin-client..."
  cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: ServiceAccount
metadata:
  name: kotlin-client
  namespace: default
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: kotlin-client-role
rules:
- apiGroups: ["*"]
  resources: ["*"]
  verbs: ["*"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: kotlin-client-binding
subjects:
- kind: ServiceAccount
  name: kotlin-client
  namespace: default
roleRef:
  kind: ClusterRole
  name: kotlin-client-role
  apiGroup: rbac.authorization.k8s.io
EOF
  echo "Gerando token para kotlin-client..."
  sleep 20
  echo "Obtendo endpoint..."
  ENDPOINT=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
  echo "Obtendo CA..."
  CA=$(kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
  TOKEN=$(kubectl create token kotlin-client --duration=87660h -n default 2>/dev/null | tr -d '\n')
  sudo tee /home/ubuntu/cluster-commands/kotlin-client.conf > /dev/null <<EOF
apiVersion: v1
kind: Config
clusters:
- name: kubeadm-cluster
  cluster:
    server: $ENDPOINT
    certificate-authority-data: $CA
contexts:
- name: kotlin-client-context
  context:
    cluster: kubeadm-cluster
    user: kotlin-client
current-context: kotlin-client-context
users:
- name: kotlin-client
  user:
    token: $TOKEN
EOF
  cat /home/ubuntu/cluster-commands/kotlin-client.conf
  sleep 5
}
install_cluster_autoscaler() {
  curl -O https://raw.githubusercontent.com/kubernetes/autoscaler/refs/heads/master/cluster-autoscaler/cloudprovider/aws/examples/cluster-autoscaler-autodiscover.yaml
  sed -i 's/<YOUR CLUSTER NAME>/'"k8s-cluster"'/g' cluster-autoscaler-autodiscover.yaml
  sed -i 's|mountPath: /etc/ssl/certs/ca-certificates.crt|mountPath: /etc/ssl/certs|g' cluster-autoscaler-autodiscover.yaml
  yq eval -i '
    (. as $doc
      | select($doc.kind=="Deployment" and $doc.metadata.name=="cluster-autoscaler")
      | .spec.template.spec.containers[0].env) = [
        {"name":"AWS_ACCESS_KEY_ID","valueFrom":{"secretKeyRef":{"name":"aws-credentials","key":"AWS_ACCESS_KEY_ID"}}},
        {"name":"AWS_SECRET_ACCESS_KEY","valueFrom":{"secretKeyRef":{"name":"aws-credentials","key":"AWS_SECRET_ACCESS_KEY"}}},
        {"name":"AWS_SESSION_TOKEN","valueFrom":{"secretKeyRef":{"name":"aws-credentials","key":"AWS_SESSION_TOKEN"}}},
        {"name":"AWS_REGION","value":"us-east-1"}
      ]
  ' cluster-autoscaler-autodiscover.yaml
  yq eval -i '
    (. as $doc
      | select($doc.kind == "Deployment" and $doc.metadata.name == "cluster-autoscaler")
      | .spec.template.spec.volumes[]
      | select(.hostPath.path == "/etc/ssl/certs/ca-bundle.crt" or .hostPath.path == "/etc/ssl/certs")
      | .hostPath.path) = "/etc/ssl/certs"
  ' cluster-autoscaler-autodiscover.yaml
  yq eval -i '
    (. as $doc
      | select($doc.kind == "Deployment" and $doc.metadata.name == "cluster-autoscaler")
      | .spec.template.spec.volumes[]
      | select(.hostPath.path == "/etc/ssl/certs")
      | .hostPath.type) = "Directory"
  ' cluster-autoscaler-autodiscover.yaml
  sleep 10
}

verify_cluster_health() {
  echo "Verificando saúde do cluster..."
  
  # Aguarda CoreDNS estar pronto
  kubectl wait --for=condition=ready pod -l k8s-app=kube-dns -n kube-system --timeout=300s
  
  # Testa resolução DNS
  kubectl run test-dns --image=busybox --restart=Never --rm -i --tty -- nslookup kubernetes.default
  
  echo "Cluster está saudável."
}
install_flannel
install_metrics_server
install_ingress
install_dashboard
install_prometheus_and_grafana
install_cluster_autoscaler
configure_kotlin_client
verify_cluster_health
