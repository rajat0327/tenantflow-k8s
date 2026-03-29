// =============================================================
// TenantFlow — Jenkins Multistage Pipeline
// Builds and configures a full Kubernetes cluster on Multipass
//
// Prerequisites on Jenkins agent:
//   - multipass installed
//   - ansible installed
//   - kubectl installed
//   - SSH key at ~/.ssh/multipass_k8s
//   - Slack plugin configured (channel: #devops)
// =============================================================

pipeline {

  agent any

  options {
    timestamps()
    ansiColor('xterm')
    timeout(time: 60, unit: 'MINUTES')
    buildDiscarder(logRotator(numToKeepStr: '10'))
    disableConcurrentBuilds()
  }

  // ── Webhook trigger — fires on every push to main ──────────
  triggers {
    githubPush()
  }

  parameters {
    choice(
      name: 'RUN_MODE',
      choices: ['full', 'provision-only', 'k8s-only', 'session1-only', 'destroy'],
      description: '''full           = everything end to end
provision-only = VMs + SSH + inventory only
k8s-only       = skip VM creation, run k8s setup
session1-only  = namespaces / quotas / taints only
destroy        = teardown all VMs'''
    )
    booleanParam(
      name: 'SKIP_STATIC_IP',
      defaultValue: false,
      description: 'Skip static IP stage (IPs already locked)'
    )
    booleanParam(
      name: 'SKIP_TLS_FIX',
      defaultValue: false,
      description: 'Skip TLS cert regeneration'
    )
    booleanParam(
      name: 'DRY_RUN',
      defaultValue: false,
      description: 'Print what would run without executing Ansible'
    )
  }

  environment {
    ANSIBLE_HOST_KEY_CHECKING = 'False'
    ANSIBLE_FORCE_COLOR       = '1'
    KUBECONFIG                = "${HOME}/.kube/config"
    SSH_KEY                   = "${HOME}/.ssh/multipass_k8s"
    SLACK_CHANNEL             = '#devops'
    GIT_REPO                  = 'tenantflow-k8s'
  }

  stages {

    // ──────────────────────────────────────────────────────────
    stage('Preflight') {
      steps {
        script {
          slackNotify('STARTED', "Build #${env.BUILD_NUMBER} started by ${currentBuild.getBuildCauses()[0]?.shortDescription ?: 'trigger'}")
        }
        sh '''
          echo "=== Tool versions ==="
          multipass version
          ansible --version | head -1
          kubectl version --client 2>/dev/null | head -1
          echo "=== SSH key ==="
          test -f "$SSH_KEY" && echo "SSH key: OK" || (echo "SSH key missing at $SSH_KEY" && exit 1)
          echo "=== Current VMs ==="
          multipass list
          echo "=== Run mode: ${RUN_MODE} ==="
        '''
      }
    }

    // ──────────────────────────────────────────────────────────
    stage('Destroy') {
      when {
        anyOf {
          expression { params.RUN_MODE == 'destroy' }
          expression { params.RUN_MODE == 'full' }
        }
      }
      steps {
        sh '''
          echo "Destroying existing VMs..."
          multipass delete master worker1 worker2 2>/dev/null || true
          multipass purge
          multipass list
        '''
      }
    }

    // ──────────────────────────────────────────────────────────
    stage('Provision VMs') {
      when {
        anyOf {
          expression { params.RUN_MODE == 'full' }
          expression { params.RUN_MODE == 'provision-only' }
        }
      }
      steps {
        sh '''
          echo "Launching Multipass VMs..."
          multipass launch --name master  --cpus 2 --memory 2G --disk 10G
          multipass launch --name worker1 --cpus 1 --memory 1536M --disk 8G
          multipass launch --name worker2 --cpus 1 --memory 1536M --disk 8G
          multipass list
        '''
      }
    }

    // ──────────────────────────────────────────────────────────
    stage('Inject SSH + Generate Inventory') {
      when {
        anyOf {
          expression { params.RUN_MODE == 'full' }
          expression { params.RUN_MODE == 'provision-only' }
        }
      }
      steps {
        sh '''
          PUB_KEY=$(cat "${SSH_KEY}.pub")
          for VM in master worker1 worker2; do
            multipass exec "$VM" -- bash -c "
              mkdir -p ~/.ssh && chmod 700 ~/.ssh
              echo '$PUB_KEY' >> ~/.ssh/authorized_keys
              chmod 600 ~/.ssh/authorized_keys
            "
            echo "SSH key injected: $VM"
          done

          sleep 5
          MASTER_IP=$(multipass info master  | grep IPv4 | awk '{print $2}')
          WORKER1_IP=$(multipass info worker1 | grep IPv4 | awk '{print $2}')
          WORKER2_IP=$(multipass info worker2 | grep IPv4 | awk '{print $2}')

          echo "master  → $MASTER_IP"
          echo "worker1 → $WORKER1_IP"
          echo "worker2 → $WORKER2_IP"

          cat > inventory.ini <<EOF
[master]
master ansible_host=${MASTER_IP} ansible_user=ubuntu ansible_ssh_private_key_file=${SSH_KEY}

[workers]
worker1 ansible_host=${WORKER1_IP} ansible_user=ubuntu ansible_ssh_private_key_file=${SSH_KEY}
worker2 ansible_host=${WORKER2_IP} ansible_user=ubuntu ansible_ssh_private_key_file=${SSH_KEY}

[all:vars]
ansible_python_interpreter=/usr/bin/python3
EOF
          cat inventory.ini

          for IP in $MASTER_IP $WORKER1_IP $WORKER2_IP; do
            ssh-keygen -R "$IP" 2>/dev/null || true
            ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 \
                -i "$SSH_KEY" ubuntu@"$IP" echo "SSH OK: $IP" || true
          done
        '''
      }
    }

    // ──────────────────────────────────────────────────────────
    stage('Common Prerequisites') {
      when {
        anyOf {
          expression { params.RUN_MODE == 'full' }
          expression { params.RUN_MODE == 'k8s-only' }
        }
      }
      steps {
        ansiblePlaybook(
          playbook: 'site.yml',
          inventory: 'inventory.ini',
          tags: 'common',
          colorized: true,
          extras: params.DRY_RUN ? '--check' : ''
        )
      }
    }

    // ──────────────────────────────────────────────────────────
    stage('Static IP Configuration') {
      when {
        allOf {
          expression { params.SKIP_STATIC_IP == false }
          anyOf {
            expression { params.RUN_MODE == 'full' }
            expression { params.RUN_MODE == 'k8s-only' }
          }
        }
      }
      steps {
        ansiblePlaybook(
          playbook: 'site.yml',
          inventory: 'inventory.ini',
          tags: 'static-ip',
          colorized: true,
          extras: params.DRY_RUN ? '--check' : ''
        )
      }
    }

    // ──────────────────────────────────────────────────────────
    stage('Master Init + Flannel') {
      when {
        anyOf {
          expression { params.RUN_MODE == 'full' }
          expression { params.RUN_MODE == 'k8s-only' }
        }
      }
      steps {
        ansiblePlaybook(
          playbook: 'site.yml',
          inventory: 'inventory.ini',
          tags: 'master',
          colorized: true,
          extras: params.DRY_RUN ? '--check' : ''
        )
      }
    }

    // ──────────────────────────────────────────────────────────
    stage('Worker Join') {
      when {
        anyOf {
          expression { params.RUN_MODE == 'full' }
          expression { params.RUN_MODE == 'k8s-only' }
        }
      }
      steps {
        ansiblePlaybook(
          playbook: 'site.yml',
          inventory: 'inventory.ini',
          tags: 'workers',
          colorized: true,
          extras: params.DRY_RUN ? '--check' : ''
        )
      }
    }

    // ──────────────────────────────────────────────────────────
    stage('TLS Certificate Fix') {
      when {
        allOf {
          expression { params.SKIP_TLS_FIX == false }
          anyOf {
            expression { params.RUN_MODE == 'full' }
            expression { params.RUN_MODE == 'k8s-only' }
          }
        }
      }
      steps {
        ansiblePlaybook(
          playbook: 'site.yml',
          inventory: 'inventory.ini',
          tags: 'tls',
          colorized: true,
          extras: params.DRY_RUN ? '--check' : ''
        )
      }
    }

    // ──────────────────────────────────────────────────────────
    stage('Session 1 — Tenant Resources') {
      when {
        anyOf {
          expression { params.RUN_MODE == 'full' }
          expression { params.RUN_MODE == 'session1-only' }
        }
      }
      steps {
        ansiblePlaybook(
          playbook: 'site.yml',
          inventory: 'inventory.ini',
          tags: 'session1',
          colorized: true,
          extras: params.DRY_RUN ? '--check' : ''
        )
      }
    }

    // ──────────────────────────────────────────────────────────
    stage('Cluster Verification') {
      when {
        expression { params.RUN_MODE != 'destroy' }
      }
      steps {
        sh '''
          multipass transfer master:/home/ubuntu/.kube/config ~/.kube/config 2>/dev/null || true

          echo ""
          echo "=== Nodes ==="
          kubectl get nodes -o wide

          echo ""
          echo "=== System pods ==="
          kubectl get pods -A

          echo ""
          echo "=== Tenant namespaces ==="
          kubectl get ns tenant-a tenant-b --show-labels 2>/dev/null || true

          echo ""
          echo "=== Resource quotas ==="
          kubectl get resourcequota -A 2>/dev/null || true

          echo ""
          echo "=== Node taints ==="
          kubectl get nodes -o jsonpath=\'{range .items[*]}{.metadata.name}{"\\t"}{.spec.taints}{"\\n"}{end}\'
        '''
      }
    }

  }

  // ── Post — Slack notifications + artifact archiving ────────
  post {
    success {
      script {
        slackNotify('SUCCESS', "Cluster ready. Nodes: master + worker1 + worker2")
      }
      archiveArtifacts artifacts: 'inventory.ini,join_command.sh', allowEmptyArchive: true
      echo '''
╔══════════════════════════════════════╗
║   TenantFlow cluster is ready! ✓    ║
╚══════════════════════════════════════╝
      '''
    }
    failure {
      script {
        slackNotify('FAILED', "Stage failed: ${env.STAGE_NAME}. Check ${env.BUILD_URL}console")
      }
      sh 'multipass list || true'
      sh 'kubectl get nodes || true'
    }
    aborted {
      script {
        slackNotify('ABORTED', "Build #${env.BUILD_NUMBER} was aborted")
      }
    }
    always {
      cleanWs(cleanWhenSuccess: false)
    }
  }
}

// ── Slack helper function ─────────────────────────────────────
def slackNotify(String status, String message) {
  def colors = [
    'STARTED' : '#439FE0',
    'SUCCESS' : '#36a64f',
    'FAILED'  : '#d9534f',
    'ABORTED' : '#f0ad4e'
  ]
  def icons = [
    'STARTED' : ':rocket:',
    'SUCCESS' : ':white_check_mark:',
    'FAILED'  : ':red_circle:',
    'ABORTED' : ':warning:'
  ]
  slackSend(
    channel: env.SLACK_CHANNEL,
    color: colors[status] ?: '#888888',
    message: """${icons[status]} *TenantFlow K8s Pipeline* | ${status}
*Repo:* ${env.GIT_REPO} | *Branch:* ${env.GIT_BRANCH ?: 'main'}
*Build:* <${env.BUILD_URL}|#${env.BUILD_NUMBER}>
${message}"""
  )
}
