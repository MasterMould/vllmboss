#!/bin/bash

# Ensure script is run as root
if [ "$EUID" -ne 0 ]; then 
  echo "Error: Please run as root (use sudo)"
  exit 1
fi

clear
echo "-------------------------------------------------------"
echo "  vLLM PRO-SUITE v8.0 (ARC A770 + HEALTH MONITOR)      "
echo "-------------------------------------------------------"

# 1. CONFIGURATION
read -p "Model Name: " MODEL_NAME
read -p "Hugging Face Token: " HF_TOKEN
read -p "Domain Name: " DOMAIN_NAME
read -p "Admin Email: " EMAIL
read -p "Quantization (none/awq/gptq) [none]: " QUANT_INPUT
QUANT_INPUT=${QUANT_INPUT:-none}
[[ "$QUANT_INPUT" != "none" ]] && QUANT_FLAG="--quantization $QUANT_INPUT" || QUANT_FLAG=""

PORT=8000
VENV_PATH="/home/vllm/vllm-venv"
BACKUP_DIR="/home/vllm/backups"

# 2. INSTALLATION (Added intel-gpu-tools for health monitoring)
apt update && apt install -y python3-venv python3-pip nginx certbot python3-certbot-nginx \
    curl clinfo intel-opencl-icd intel-level-zero-gpu level-zero \
    libnginx-mod-http-auth-pam build-essential logrotate docker.io tar \
    intel-gpu-tools xpu-smi

# 3. SETUP VENV & LOGS
id -u vllm &>/dev/null || useradd -m -s /bin/bash vllm
mkdir -p $BACKUP_DIR && chown vllm:vllm $BACKUP_DIR
sudo -u vllm python3 -m venv $VENV_PATH
sudo -u vllm $VENV_PATH/bin/pip install --upgrade pip torch torchvision torchaudio --index-url https://download.pytorch.org/whl/nightly/xpu
sudo -u vllm bash -c "VLLM_TARGET_DEVICE=xpu $VENV_PATH/bin/pip install vllm"

# 4. SYSTEMD SERVICE
cat <<EOF > /etc/systemd/system/vllm.service
[Unit]
Description=vLLM OpenAI Server (Intel XPU)
After=network.target

[Service]
Type=simple
User=vllm
Group=vllm
WorkingDirectory=/home/vllm
Environment="HUGGING_FACE_HUB_TOKEN=$HF_TOKEN"
Environment="PATH=$VENV_PATH/bin:$PATH"
Environment="VLLM_TARGET_DEVICE=xpu"
Environment="SYCL_PI_LEVEL_ZERO_USE_IMMEDIATE_COMMANDLISTS=1"
ExecStart=/bin/sh -c '$VENV_PATH/bin/python -m vllm.entrypoints.openai.api_server \\
    --model $MODEL_NAME --host 127.0.0.1 --port $PORT \\
    --gpu-memory-utilization 0.85 --max-model-len 4096 \\
    --dtype bfloat16 $QUANT_FLAG --trust-remote-code >> /var/log/vllm.log 2>&1'
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

touch /var/log/vllm.log && chown vllm:vllm /var/log/vllm.log

# 5. OPEN WEBUI
docker run -d -p 3000:8080 -v open-webui:/app/backend/data \
    -e OPENAI_API_BASE_URL="http://127.0.0.1:$PORT/v1" \
    -e OPENAI_API_KEY="pam" --name open-webui --restart always \
    ghcr.io/open-webui/open-webui:main

# 6. NGINX + PAM + SSL
cat <<EOF > /etc/pam.d/nginx
auth required pam_unix.so
account required pam_unix.so
EOF
usermod -aG shadow www-data

NGINX_CONF="/etc/nginx/sites-available/vllm"
cat <<EOF > $NGINX_CONF
server {
    listen 80;
    server_name $DOMAIN_NAME;
    auth_pam "System Login Required";
    auth_pam_service_name "nginx";
    location /v1 { proxy_pass http://127.0.0.1:$PORT; proxy_read_timeout 600; }
    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
    }
}
EOF
ln -s $NGINX_CONF /etc/nginx/sites-enabled/
rm -f /etc/nginx/sites-enabled/default
certbot --nginx -d $DOMAIN_NAME --non-interactive --agree-tos -m $EMAIL

systemctl daemon-reload && systemctl restart vllm && systemctl restart nginx

# 7. INTERACTIVE DASHBOARD (Resource Monitoring Integration)
while true; do
    echo -e "\n--- vLLM CONTROL CENTER ---"
    echo "1) Logs      2) Update    3) GPU HEALTH (VRAM/Temp)"
    echo "4) Restart   5) BACKUP    6) RESTORE"
    echo "7) Exit"
    read -p "Select [7]: " Choice
    case $Choice in
        1) tail -f /var/log/vllm.log ;;
        2) sudo -u vllm $VENV_PATH/bin/pip install --upgrade vllm torch --index-url https://download.pytorch.org/whl/nightly/xpu
           docker pull ghcr.io/open-webui/open-webui:main && systemctl restart vllm ;;
        3) 
            echo -e "\n[LIVE ARC A770 HEALTH STATUS]"
            echo "Press Ctrl+C to exit Health View"
            # intel_gpu_top provides real-time engine/frequency/vram data
            # xpu-smi provides temperature and power data
            sudo intel_gpu_top -s 1
            ;;
        4) systemctl restart vllm && systemctl restart nginx ;;
        5) 
            TS=$(date +%Y%m%d_%H%M%S)
            tar --exclude='*venv*' -czf "$BACKUP_DIR/vllm_snap_$TS.tar.gz" /etc/nginx/sites-available/vllm /etc/systemd/system/vllm.service /var/lib/docker/volumes/open-webui/_data
            echo "Backup saved." ;;
        6)
            ls $BACKUP_DIR
            read -p "File to restore: " RF
            [ -f "$BACKUP_DIR/$RF" ] && tar -xzf "$BACKUP_DIR/$RF" -C / && systemctl daemon-reload && echo "Restored." ;;
        7) exit 0 ;;
    esac
done
