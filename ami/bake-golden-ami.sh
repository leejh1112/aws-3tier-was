#!/bin/bash
# ==============================================================================
# bake-golden-ami.sh — Ubuntu 24.04 WAS Golden AMI 제작 스크립트
# OS: Ubuntu Server 24.04 LTS | Runtime: Amazon Corretto 11 LTS | Engine: Apache Tomcat 9.0.86
# 역할: OS 의존성 및 런타임 설치, 20GB 순수 엔진 불변 동결, JVM 튜닝, 서비스 등록
# (보조 10GB EBS 볼륨은 ASG 시작 템플릿 및 런타임 launch-template/user-data.sh에서 전담)
# ==============================================================================

set -e

# ------------------------------------------------------------------------------
# Step 1. 실행 로그 리다이렉션
# ------------------------------------------------------------------------------
exec > >(tee /var/log/user-data.log | logger -t user-data -s 2>/dev/console) 2>&1
echo "[INFO] ========================================================"
echo "[INFO] Starting WAS Tier Pure Golden AMI Provisioning..."
echo "[INFO] Start Time: $(date)"
echo "[INFO] ========================================================"

export DEBIAN_FRONTEND=noninteractive

# ------------------------------------------------------------------------------
# Step 2. 시스템 의존성 및 필수 패키지 설치
# ------------------------------------------------------------------------------
echo "[INFO] [1/7] Installing System Dependencies & Amazon Corretto 11 LTS..."
apt-get update -y
apt-get install -y curl unzip xfsprogs binutils jq

# Amazon Corretto 11 LTS 설치
curl -sSL -o /tmp/corretto11.deb https://corretto.aws/downloads/latest/amazon-corretto-11-x64-linux-jdk.deb
apt-get install -y /tmp/corretto11.deb
rm -f /tmp/corretto11.deb

export JAVA_HOME="/usr/lib/jvm/java-11-amazon-corretto"
echo "[INFO] Verified JAVA_HOME: ${JAVA_HOME}"

# AWS CLI v2 설치
if ! command -v aws &> /dev/null; then
    echo "[INFO] Installing AWS CLI v2..."
    curl -sSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "/tmp/awscliv2.zip"
    unzip -q /tmp/awscliv2.zip -d /tmp
    /tmp/aws/install
    rm -rf /tmp/aws /tmp/awscliv2.zip
    echo "[INFO] AWS CLI v2 installed successfully."
fi

# Amazon CloudWatch Agent 설치
if [ ! -f "/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl" ]; then
    echo "[INFO] Installing Amazon CloudWatch Agent..."
    curl -sSL "https://amazoncloudwatch-agent.s3.amazonaws.com/ubuntu/amd64/latest/amazon-cloudwatch-agent.deb" -o "/tmp/amazon-cloudwatch-agent.deb"
    dpkg -i -E /tmp/amazon-cloudwatch-agent.deb
    rm -f /tmp/amazon-cloudwatch-agent.deb
    echo "[INFO] Amazon CloudWatch Agent installed successfully."
fi

# ------------------------------------------------------------------------------
# Step 3. 톰캣 로그 기본 디렉토리 준비
# (보조 10GB EBS 볼륨은 ASG 시작 템플릿에서 장착되며 런타임 launch-template/user-data.sh에서 마운트)
# ------------------------------------------------------------------------------
echo "[INFO] [2/7] Preparing /var/log/tomcat base directory for Pure Golden AMI..."
mkdir -p /var/log/tomcat
chmod 755 /var/log/tomcat

# ------------------------------------------------------------------------------
# Step 4. tomcat 시스템 계정 생성 및 Apache Tomcat 9 바이너리 설치
# ------------------------------------------------------------------------------
echo "[INFO] [3/7] Installing Apache Tomcat 9.0.86 Pure Runtime Engine..."
useradd -r -m -U -d /opt/tomcat -s /bin/false tomcat 2>/dev/null || true

TOMCAT_VERSION="9.0.86"
mkdir -p /opt/tomcat
curl -sSL "https://archive.apache.org/dist/tomcat/tomcat-9/v${TOMCAT_VERSION}/bin/apache-tomcat-${TOMCAT_VERSION}.tar.gz" | tar -xz -C /opt/tomcat --strip-components=1

# 불필요한 기본 앱 및 관리자 콘솔 제거 (임의 WAR 배포 백도어 차단)
rm -rf /opt/tomcat/webapps/docs /opt/tomcat/webapps/examples /opt/tomcat/webapps/manager /opt/tomcat/webapps/host-manager

# tomcat-users.xml 빈 파일 초기화 및 접근 권한 차단(600)
cat << 'EOF' > /opt/tomcat/conf/tomcat-users.xml
<?xml version="1.0" encoding="UTF-8"?>
<tomcat-users xmlns="http://tomcat.apache.org/xml" version="1.0">
</tomcat-users>
EOF
chmod 600 /opt/tomcat/conf/tomcat-users.xml
chown tomcat:tomcat /opt/tomcat/conf/tomcat-users.xml

# 로그 디렉토리 심볼릭 링크 및 작업 디렉토리 생성
rm -rf /opt/tomcat/logs
ln -s /var/log/tomcat /opt/tomcat/logs
mkdir -p /opt/tomcat/temp /opt/tomcat/work /opt/tomcat/webapps
chown -R tomcat:tomcat /opt/tomcat /var/log/tomcat

# ------------------------------------------------------------------------------
# Step 5. JVM 환경설정 및 튜닝 (setenv.sh)
# ------------------------------------------------------------------------------
echo "[INFO] [4/7] Configuring setenv.sh with Production JVM Options..."
cat << 'EOF' > /opt/tomcat/bin/setenv.sh
#!/bin/bash
export JAVA_HOME="/usr/lib/jvm/java-11-amazon-corretto"
export CATALINA_PID="/opt/tomcat/temp/tomcat.pid"
export JAVA_OPTS="-Djava.awt.headless=true -server \
-Xms2048m -Xmx2048m \
-XX:MetaspaceSize=128m -XX:MaxMetaspaceSize=256m \
-XX:+UseG1GC \
-XX:MaxGCPauseMillis=200 \
-XX:InitiatingHeapOccupancyPercent=45 \
-XX:G1ReservePercent=15 \
-Dsun.net.inetaddr.ttl=10 \
-Dfile.encoding=UTF-8 \
-Djava.security.egd=file:/dev/./urandom"
EOF
chmod +x /opt/tomcat/bin/setenv.sh

# ------------------------------------------------------------------------------
# Step 6. L7 헬스체크 정적 파일(/health.html) 배치
# ------------------------------------------------------------------------------
echo "[INFO] [5/7] Setting up L7 Health Check (/health.html) for Pure Engine Verification..."
mkdir -p /opt/tomcat/webapps/ROOT
cat << 'HTMLEOF' > /opt/tomcat/webapps/ROOT/health.html
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <title>Health Check</title>
</head>
<body>
    OK
</body>
</html>
HTMLEOF

chown -R tomcat:tomcat /opt/tomcat /var/log/tomcat
chmod +x /opt/tomcat/bin/*.sh
chmod 755 /opt/tomcat /opt/tomcat/webapps
chmod 644 /opt/tomcat/webapps/ROOT/health.html

# ------------------------------------------------------------------------------
# Step 7. systemd tomcat 서비스 유닛 등록 및 기동
# ------------------------------------------------------------------------------
echo "[INFO] [6/7] Registering systemd tomcat service and starting..."
cat << 'EOF' > /etc/systemd/system/tomcat.service
[Unit]
Description=Apache Tomcat 9 Web Application Server
After=network.target

[Service]
Type=forking
User=tomcat
Group=tomcat
Environment="JAVA_HOME=/usr/lib/jvm/java-11-amazon-corretto"
Environment="CATALINA_HOME=/opt/tomcat"
Environment="CATALINA_BASE=/opt/tomcat"
Environment="CATALINA_PID=/opt/tomcat/temp/tomcat.pid"
ExecStart=/opt/tomcat/bin/startup.sh
ExecStop=/opt/tomcat/bin/shutdown.sh 30 -force
Restart=always
RestartSec=10
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl start tomcat

# ------------------------------------------------------------------------------
# Step 8. 톰캣 엔진 기동 대기 및 L7 헬스체크 검증
# ------------------------------------------------------------------------------
echo "[INFO] Waiting 5s for Tomcat pure engine to bind port 8080..."
sleep 5
systemctl status tomcat --no-pager

echo "[INFO] Testing Pure Engine L7 Health Check (/health.html):"
HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" http://localhost:8080/health.html || echo "000")
echo "[INFO] Pure Engine Health Check Response: ${HTTP_STATUS}"

if [ "${HTTP_STATUS}" = "200" ]; then
    echo "[INFO] ========================================================"
    echo "[INFO] Tomcat 9 런타임 엔진 정상 기동 확인 완료 (200 OK)!"
    echo "[INFO] 1계층 Pure Golden AMI 생성을 위한 동결 및 클린업을 진행합니다."
    echo "[INFO] ========================================================"
else
    echo "[WARN] /health.html 응답 이상 (${HTTP_STATUS}) — catalina.out 확인 필요"
fi

# ------------------------------------------------------------------------------
# Step 9. 골든 AMI 동결 (서비스 정지, 부팅 시 선기동 방지, 임시/로그 파일 제거)
# ------------------------------------------------------------------------------
echo "[INFO] [7/7] Freezing Pure Engine: stopping and disabling tomcat..."
systemctl stop tomcat
systemctl disable tomcat

echo "[INFO] Cleaning up runtime caches, logs, and temp directories..."
rm -rf /opt/tomcat/logs/* /opt/tomcat/work/* /opt/tomcat/temp/* /var/log/tomcat/*
rm -f /var/log/user-data.log

echo "[INFO] ========================================================"
echo "[INFO] Pure Golden AMI 제작 준비가 끝났습니다."
echo "[INFO] 인스턴스를 중지(Stop)한 뒤 'vetcore-was-ami'로 AMI를 생성하세요."
echo "[INFO] End Time: $(date)"
echo "[INFO] ========================================================"

