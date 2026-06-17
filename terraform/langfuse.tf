
################################################################################
# Langfuse - LLM Observability
################################################################################

locals {
  langfuse_values = {
    langfuse = {
      salt     = { value = "workshop-salt-2026" }
      nextauth = { secret = { value = "workshop-nextauth-secret-2026" } }
      resources = {
        limits   = { cpu = "2", memory = "4Gi" }
        requests = { cpu = "2", memory = "4Gi" }
      }
      ingress = {
        enabled   = true
        className = "alb"
        annotations = {
          "alb.ingress.kubernetes.io/scheme"      = "internet-facing"
          "alb.ingress.kubernetes.io/target-type" = "ip"
        }
        hosts = [
          {
            paths = [
              { path = "/", pathType = "Prefix" }
            ]
          }
        ]
      }
      web = {
        livenessProbe = {
          initialDelaySeconds = 300
          failureThreshold    = 30
          periodSeconds       = 30
        }
        readinessProbe = {
          initialDelaySeconds = 60
          failureThreshold    = 30
          periodSeconds       = 15
        }
        pod = {
          additionalEnv = [
            { name = "LANGFUSE_INIT_ORG_ID", value = "anycompany-shop" },
            { name = "LANGFUSE_INIT_ORG_NAME", value = "AnyCompany Shop" },
            { name = "LANGFUSE_INIT_PROJECT_ID", value = "customer-agent" },
            { name = "LANGFUSE_INIT_PROJECT_NAME", value = "AnyCompany Shop" },
            { name = "LANGFUSE_INIT_PROJECT_PUBLIC_KEY", value = "pk-lf-workshop" },
            { name = "LANGFUSE_INIT_PROJECT_SECRET_KEY", value = "sk-lf-workshop" },
            { name = "LANGFUSE_INIT_USER_EMAIL", value = "admin@workshop.local" },
            { name = "LANGFUSE_INIT_USER_NAME", value = "Workshop Admin" },
            { name = "LANGFUSE_INIT_USER_PASSWORD", value = "workshop2025" },
            { name = "TELEMETRY_ENABLED", value = "false" },
          ]
        }
      }
    }
    postgresql = {
      image = {
        registry   = "docker.io"
        repository = "bitnamilegacy/postgresql"
        tag        = "17.3.0-debian-12-r1"
      }
      auth = { username = "langfuse", password = "langfuse-workshop-2025" }
    }
    clickhouse = {
      image = {
        registry   = "docker.io"
        repository = "bitnamilegacy/clickhouse"
        tag        = "25.2.1-debian-12-r0"
      }
      auth         = { password = "clickhouse-workshop-2025" }
      shards       = 1
      replicaCount = 1
      resources = {
        limits   = { cpu = "2", memory = "8Gi" }
        requests = { cpu = "2", memory = "8Gi" }
      }
      zookeeper = {
        image = {
          registry   = "docker.io"
          repository = "bitnamilegacy/zookeeper"
          tag        = "3.9.3-debian-12-r8"
        }
        replicaCount = 1
        resources = {
          limits   = { cpu = "2", memory = "4Gi" }
          requests = { cpu = "2", memory = "4Gi" }
        }
      }
    }
    redis = {
      image = {
        registry   = "docker.io"
        repository = "bitnamilegacy/valkey"
        tag        = "8.0.2-debian-12-r2"
      }
      auth = { password = "redis-workshop-2025" }
      primary = {
        resources = {
          limits   = { cpu = "1", memory = "2Gi" }
          requests = { cpu = "1", memory = "2Gi" }
        }
      }
    }
    s3 = {
      image = {
        registry   = "docker.io"
        repository = "bitnamilegacy/minio"
        tag        = "2024.12.18-debian-12-r1"
      }
      auth = { rootPassword = "minio-workshop-2025" }
      resources = {
        limits   = { cpu = "2", memory = "4Gi" }
        requests = { cpu = "2", memory = "4Gi" }
      }
    }
  }
}

# Step 1: Install with web/worker replicas=0 (infra only)
resource "helm_release" "langfuse" {
  name             = "langfuse"
  repository       = "https://langfuse.github.io/langfuse-k8s"
  chart            = "langfuse"
  namespace        = "langfuse"
  create_namespace = true
  wait             = false
  timeout          = 600

  values = [yamlencode(merge(local.langfuse_values, {
    langfuse = merge(local.langfuse_values.langfuse, {
      web    = merge(local.langfuse_values.langfuse.web, { replicas = 0 })
      worker = { replicas = 0 }
    })
  }))]

  depends_on = [time_sleep.wait_60_seconds]
}

# Step 2: Wait for infra pods, then scale up web/worker
resource "null_resource" "langfuse_wait_and_enable" {
  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -e
      aws eks update-kubeconfig --name ${module.eks.cluster_name} --region ${local.region}

      # Ensure web/worker are at 0 replicas before waiting for infra.
      # Helm values set replicas=0 but upgrades may not re-apply if release exists.
      echo "Scaling web and worker to 0..."
      kubectl scale deploy -n langfuse langfuse-web --replicas=0 2>/dev/null || true
      kubectl scale deploy -n langfuse langfuse-worker --replicas=0 2>/dev/null || true

      echo "Waiting for ClickHouse pods to be scheduled..."
      for i in $(seq 1 10); do
        PODS=$(kubectl get pods -l app.kubernetes.io/name=clickhouse -n langfuse --no-headers 2>/dev/null | wc -l)
        if [ "$PODS" -gt 0 ]; then
          echo "ClickHouse pods found."
          break
        fi
        echo "Attempt $i/10: No ClickHouse pods yet, waiting 30s..."
        sleep 30
      done

      echo "Waiting for ClickHouse to become ready..."
      for i in $(seq 1 5); do
        if kubectl wait --for=condition=ready pod -l app.kubernetes.io/name=clickhouse -n langfuse --timeout=180s 2>/dev/null; then
          echo "ClickHouse is ready."
          break
        fi
        echo "Attempt $i/5: ClickHouse not ready, deleting pods to force reschedule..."
        kubectl delete pod -l app.kubernetes.io/name=clickhouse -n langfuse --ignore-not-found
        sleep 30
      done

      # Verify ClickHouse Service is reachable on port 9000 (TCP, used by migrations)
      # Must test from outside the CH pod — same network path langfuse-web uses.
      echo "Verifying ClickHouse Service is reachable on port 9000..."
      for i in $(seq 1 30); do
        if kubectl run ch-check --rm -i -n langfuse --image=busybox --restart=Never -- \
          sh -c "nc -z langfuse-clickhouse 9000" 2>/dev/null; then
          echo "ClickHouse Service port 9000 is reachable."
          break
        fi
        kubectl delete pod ch-check -n langfuse --ignore-not-found 2>/dev/null
        if [ "$i" = "30" ]; then
          echo "ERROR: ClickHouse Service not reachable after 5 minutes"
          exit 1
        fi
        echo "Attempt $i/30: ClickHouse Service not reachable yet, waiting 10s..."
        sleep 10
      done

      echo "Waiting for PostgreSQL to become ready..."
      kubectl wait --for=condition=ready pod -l app.kubernetes.io/name=postgresql -n langfuse --timeout=300s

      # Verify PG is actually accepting connections, not just "pod ready".
      # Prisma migrations will fail fast (P1001) if PG isn't answering yet.
      echo "Verifying PostgreSQL is accepting connections..."
      for i in $(seq 1 30); do
        if kubectl exec -n langfuse langfuse-postgresql-0 -- pg_isready -U postgres 2>&1 | grep -q "accepting connections"; then
          echo "PostgreSQL is accepting connections."
          break
        fi
        if [ "$i" = "30" ]; then
          echo "ERROR: PostgreSQL not accepting connections after 5 minutes"
          exit 1
        fi
        echo "Attempt $i/30: PG not accepting yet, waiting 10s..."
        sleep 10
      done

      echo "Waiting for Redis to become ready..."
      kubectl wait --for=condition=ready pod -l app.kubernetes.io/name=redis -n langfuse --timeout=300s

      echo "All infra pods ready. Scaling up langfuse-web (runs DB migrations)..."
      kubectl scale deploy -n langfuse langfuse-web --replicas=1

      # Wait for web to finish migrations and become ready.
      # Probes are configured with ~20 min of tolerance so migrations on a
      # cold ClickHouse won't get killed mid-run.
      echo "Waiting for langfuse-web rollout to complete (up to 20 min)..."
      if ! kubectl rollout status deploy/langfuse-web -n langfuse --timeout=20m; then
        echo "langfuse-web did not become ready. Attempting dirty-migration recovery..."

        # Dirty state recovery: clear the dirty flag in ClickHouse and restart web.
        # Harmless if there are no dirty rows.
        CH_PW=$(kubectl get secret -n langfuse langfuse-clickhouse -o jsonpath='{.data.admin-password}' 2>/dev/null | base64 -d || echo "clickhouse-workshop-2025")
        kubectl exec -n langfuse langfuse-clickhouse-shard0-0 -- \
          clickhouse-client --user default --password "$CH_PW" \
          --query "ALTER TABLE schema_migrations UPDATE dirty = 0 WHERE dirty = 1" 2>&1 || true

        echo "Deleting crashed web pod to force restart..."
        kubectl delete pod -n langfuse -l app=web --ignore-not-found --wait=false

        echo "Retrying langfuse-web rollout (up to 15 min)..."
        kubectl rollout status deploy/langfuse-web -n langfuse --timeout=15m
      fi

      echo "langfuse-web ready. Scaling up langfuse-worker..."
      kubectl scale deploy -n langfuse langfuse-worker --replicas=1

      echo "Waiting for langfuse-worker rollout to complete (up to 10 min)..."
      kubectl rollout status deploy/langfuse-worker -n langfuse --timeout=10m

      echo "Langfuse is fully running."
    EOT
  }

  depends_on = [helm_release.langfuse]
}


################################################################################
# Agent Configuration ConfigMap
################################################################################

resource "kubernetes_config_map_v1" "agent_config" {
  metadata {
    name      = "agent-config"
    namespace = "default"
  }

  data = {
    LITELLM_BASE_URL    = "http://litellm.litellm.svc.cluster.local:4000/v1"
    LITELLM_API_KEY     = local.litellm_master_key
    LANGFUSE_PUBLIC_KEY = "pk-lf-workshop"
    LANGFUSE_SECRET_KEY = "sk-lf-workshop"
    LANGFUSE_BASE_URL   = "http://langfuse-web.langfuse.svc.cluster.local:3000"
    MILVUS_URI          = "http://milvus.milvus.svc.cluster.local:19530"
  }

  depends_on = [module.eks]
}
