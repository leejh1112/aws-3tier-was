#!/bin/bash
# user-data.sh — Golden AMI로 만든 WAS가 시작할 때 실행하는 스크립트 (시작 템플릿 User Data)
set -euo pipefail
exec > >(tee /var/log/user-data.log | logger -t user-data -s 2>/dev/console) 2>&1
echo "[INFO] WAS 프로비저닝 시작: $(date '+%F %T')"

# 0. apt 자동 업데이트 차단
systemctl stop apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
systemctl disable --now apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true

# 1. IMDSv2 조회
IMDS_T=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
AWS_REGION=$(curl -s -H "X-aws-ec2-metadata-token: ${IMDS_T}" http://169.254.169.254/latest/meta-data/placement/region)
INSTANCE_ID=$(curl -s -H "X-aws-ec2-metadata-token: ${IMDS_T}" http://169.254.169.254/latest/meta-data/instance-id)

# 2. 보조 10GB EBS 마운트 (루트 디스크 제외 및 30초 대기)
ROOT_DISK=$(lsblk -rno PKNAME,MOUNTPOINT | awk '$2=="/" {print $1; exit}')
[ -z "${ROOT_DISK}" ] && ROOT_DISK=$(lsblk -dno PKNAME "$(findmnt -nvo SOURCE / 2>/dev/null)" 2>/dev/null || true)
if [ -z "${ROOT_DISK}" ] || [ "${ROOT_DISK}" = "root" ]; then
    ROOT_SRC=$(readlink -f "$(findmnt -nvo SOURCE / 2>/dev/null || true)")
    ROOT_DISK=$(basename "${ROOT_SRC}" | sed -E 's/p?[0-9]+$//')
    [ "${ROOT_DISK}" = "root" ] && ROOT_DISK="nvme0n1"
fi

DATA_DEV=""
for ((i=1; i<=30; i++)); do
    DATA_DEV=$(lsblk -dpno NAME,TYPE | awk -v r="${ROOT_DISK}" '$2=="disk" && $1 !~ r {print $1; exit}')
    [ -n "${DATA_DEV}" ] && [ -b "${DATA_DEV}" ] && break
    sleep 1
done
[ -z "${DATA_DEV}" ] && { echo "[FATAL] 보조 10GB EBS 미감지"; exit 1; }

# 루트 디스크 포맷 방지: 선택된 디바이스에 루트(/) 마운트 포함 여부 강제 검증
if lsblk -rno MOUNTPOINT "${DATA_DEV}" 2>/dev/null | grep -qx "/"; then
    echo "[FATAL] 보조 디바이스(${DATA_DEV})가 루트(/) 포함! 포맷 중단." >&2; exit 1
fi

mkdir -p /var/log/tomcat
[ -z "$(lsblk -no FSTYPE "${DATA_DEV}" 2>/dev/null)" ] && mkfs -t xfs "${DATA_DEV}"
mountpoint -q /var/log/tomcat || mount "${DATA_DEV}" /var/log/tomcat
DEV_UUID=$(blkid -s UUID -o value "${DATA_DEV}" 2>/dev/null || true)
[ -n "${DEV_UUID}" ] && ! grep -q "${DEV_UUID}" /etc/fstab && echo "UUID=${DEV_UUID} /var/log/tomcat xfs defaults,nofail 0 2" >> /etc/fstab
chown -R tomcat:tomcat /var/log/tomcat
rm -rf /opt/tomcat/logs && ln -s /var/log/tomcat /opt/tomcat/logs && chown -h tomcat:tomcat /opt/tomcat/logs

# 3. SSM 조회 (Fail-Fast)
SSM_P="/vetcore/prod/was"
get_ssm() {
    local p="$1" def="$2" req="${3:-false}" opt=""
    [ "${4:-false}" = "true" ] && opt="--with-decryption"
    local v
    if v=$(aws ssm get-parameter --name "$p" $opt --region "$AWS_REGION" --query "Parameter.Value" --output text 2>&1); then
        echo "$v"
    elif [ "$req" = "true" ]; then
        echo "[FATAL] SSM 누락: $p ($v)" >&2; exit 1
    else
        echo "$def"
    fi
}

DB_HOST=$(get_ssm "${SSM_P}/db-host" "" true)
[ -z "${DB_HOST}" ] && { echo "[FATAL] DB_HOST 누락"; exit 1; }
DB_PORT=$(get_ssm "${SSM_P}/db-port" "3306")
DB_NAME=$(get_ssm "${SSM_P}/db-name" "petclinic")
DB_USER=$(get_ssm "${SSM_P}/db-user" "petclinic-app")
DB_PASSWORD=$(get_ssm "${SSM_P}/db-password" "" true true)
[ -z "${DB_PASSWORD}" ] && { echo "[FATAL] DB_PASSWORD 누락"; exit 1; }

DBCP_INIT=$(get_ssm "${SSM_P}/dbcp-initial-size" "10")
DBCP_MAX=$(get_ssm "${SSM_P}/dbcp-max-active" "30")
DBCP_WAIT=$(get_ssm "${SSM_P}/dbcp-max-wait" "5000")
DBCP_IDLE=$(get_ssm "${SSM_P}/dbcp-min-idle" "5")

S3_BUCKET=$(get_ssm "/vetcore/prod/s3/bucket" "" true)
[ -z "${S3_BUCKET}" ] && { echo "[FATAL] S3_BUCKET 누락"; exit 1; }
S3_BUCKET="${S3_BUCKET#s3://}"; S3_BUCKET="${S3_BUCKET%/}"
S3_WAR_URI="s3://${S3_BUCKET}/petclinic.war"
S3_LOG_BUCKET=$(get_ssm "/vetcore/prod/s3/log-bucket" "${S3_BUCKET}")
S3_LOG_BUCKET="${S3_LOG_BUCKET#s3://}"; S3_LOG_BUCKET="${S3_LOG_BUCKET%/}"

# 4. 환경 변수 및 JDBC 주입 (setenv.sh)
cat > /etc/tomcat-env << EOF
DB_HOST=${DB_HOST}
DB_PORT=${DB_PORT}
DB_NAME=${DB_NAME}
DB_USER=${DB_USER}
DB_PASSWORD=${DB_PASSWORD}
DBCP_INITIAL_SIZE=${DBCP_INIT}
DBCP_MAX_ACTIVE=${DBCP_MAX}
DBCP_MAX_WAIT=${DBCP_WAIT}
DBCP_MIN_IDLE=${DBCP_IDLE}
EOF
chmod 600 /etc/tomcat-env && chown root:root /etc/tomcat-env
echo "org.apache.tomcat.util.digester.PROPERTY_SOURCE=org.apache.tomcat.util.digester.EnvironmentPropertySource" >> /opt/tomcat/conf/catalina.properties

mkdir -p /opt/tomcat/bin
touch /opt/tomcat/bin/setenv.sh
sed -i '/# RDS JDBC/,+5d' /opt/tomcat/bin/setenv.sh 2>/dev/null || true
cat >> /opt/tomcat/bin/setenv.sh << 'EOF'
# RDS JDBC 시스템 프로퍼티 주입 (URL 앰퍼샌드 eval 분리 방어 이중 따옴표)
export JAVA_OPTS="${JAVA_OPTS} -Djdbc.driverClassName=com.mysql.cj.jdbc.Driver \"-Djdbc.url=jdbc:mysql://${DB_HOST}:${DB_PORT}/${DB_NAME}?useSSL=false&allowPublicKeyRetrieval=true&serverTimezone=Asia/Seoul\" -Djdbc.username=${DB_USER} -Djdbc.password=${DB_PASSWORD} -Djdbc.initialSize=${DBCP_INITIAL_SIZE} -Djdbc.maxActive=${DBCP_MAX_ACTIVE} -Djdbc.maxWait=${DBCP_MAX_WAIT} -Djdbc.minIdle=${DBCP_MIN_IDLE}"
EOF
chmod 755 /opt/tomcat/bin/setenv.sh && chown tomcat:tomcat /opt/tomcat/bin/setenv.sh

mkdir -p /etc/systemd/system/tomcat.service.d
cat > /etc/systemd/system/tomcat.service.d/override.conf << 'EOF'
[Unit]
RequiresMountsFor=/var/log/tomcat
[Service]
EnvironmentFile=/etc/tomcat-env
TimeoutStopSec=70
EOF
systemctl daemon-reload

# 5. S3 애플리케이션 및 설정 배포 (Fail-Fast)
rm -rf /opt/tomcat/webapps/petclinic /opt/tomcat/webapps/petclinic.war /opt/tomcat/work/Catalina/localhost/petclinic
aws s3 cp "${S3_WAR_URI}" /opt/tomcat/webapps/petclinic.war --region "${AWS_REGION}" || { echo "[FATAL] S3 WAR 실패: ${S3_WAR_URI}"; exit 1; }

for cfg in server.xml context.xml; do
    aws s3 cp "s3://${S3_BUCKET}/${cfg}" "/opt/tomcat/conf/${cfg}" --region "${AWS_REGION}" || { echo "[FATAL] S3 ${cfg} 실패"; exit 1; }
done

mkdir -p /opt/tomcat/webapps/ROOT && echo "OK" > /opt/tomcat/webapps/ROOT/health.html
chown -R tomcat:tomcat /opt/tomcat/webapps /opt/tomcat/lib /opt/tomcat/conf
chmod 644 /opt/tomcat/webapps/petclinic.war /opt/tomcat/webapps/ROOT/health.html /opt/tomcat/conf/server.xml /opt/tomcat/conf/context.xml

# 6. CloudWatch Agent, logrotate, S3 오프로더
[ -f "/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl" ] && \
    /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a fetch-config -m ec2 -s -c ssm:${SSM_P}/cw-agent-config 2>/dev/null || true

cat << 'EOF' > /etc/logrotate.d/tomcat
/var/log/tomcat/*.out /var/log/tomcat/*.log /var/log/tomcat/*.json {
    su tomcat tomcat
    daily
    maxsize 500M
    rotate 14
    compress
    missingok
    notifempty
    copytruncate
}
EOF
chmod 644 /etc/logrotate.d/tomcat

AWS_BIN=$(which aws 2>/dev/null || echo "/usr/bin/aws")
cat << EOF > /usr/local/bin/was-log-offloader.sh
#!/bin/bash
set -euo pipefail
LDIR="/var/log/tomcat"
S3_B="${S3_LOG_BUCKET}"
REG="${AWS_REGION}"
IID="${INSTANCE_ID}"
CLI="${AWS_BIN}"
MODE="\${1:-cron}"

upload() {
    local f="\$1" b=\$(basename "\$1")
    local d=\$(echo "\$b" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}' | head -n 1 || date '+%Y-%m-%d')
    \${CLI} s3 cp "\$f" "s3://\${S3_B}/tomcat/access-log/year=\${d:0:4}/month=\${d:5:2}/day=\${d:8:2}/\${IID}_\${b}" --region "\${REG}" --no-progress && rm -f "\$f"
}

upload_gz() {
    find "\${LDIR}" -maxdepth 1 -type f -name "*.gz" | while read -r f; do upload "\$f"; done
}

if [ "\${MODE}" = "--shutdown" ]; then
    /opt/tomcat/bin/shutdown.sh 5 -force 2>/dev/null || true
    pkill -f 'org.apache.catalina.startup.Bootstrap' 2>/dev/null || true
    /usr/sbin/logrotate -f /etc/logrotate.d/tomcat 2>/dev/null || true
    upload_gz
    for f in "\${LDIR}"/*.{json,log,out}; do [ -s "\$f" ] && gzip -f "\$f" && upload "\${f}.gz"; done 2>/dev/null || true
    exit 0
fi

USAGE=\$(df -P "\${LDIR}" 2>/dev/null | awk 'NR==2 {print \$5}' | tr -d '%' || echo "0")
if [ "\${USAGE:-0}" -ge 70 ]; then
    /usr/sbin/logrotate -f /etc/logrotate.d/tomcat 2>/dev/null || true
    upload_gz
    for f in "\${LDIR}"/localhost_access_log.*.json; do
        [[ "\$f" != *"\$(date '+%Y-%m-%d')"* ]] && [ -f "\$f" ] && gzip -f "\$f" && upload "\${f}.gz"
    done 2>/dev/null || true
fi
YLOG="localhost_access_log.\$(date -d 'yesterday' '+%Y-%m-%d').json"
[ -f "\${LDIR}/\${YLOG}" ] && gzip -f "\${LDIR}/\${YLOG}" && upload "\${LDIR}/\${YLOG}.gz"
EOF
chmod 755 /usr/local/bin/was-log-offloader.sh

# Vixie Cron 규격: 마지막 줄 명시적 빈 줄 필수
cat << 'EOF' > /etc/cron.d/was-log-management
*/5 * * * * root /usr/local/bin/was-log-offloader.sh >/dev/null 2>&1
5 0 * * * root /usr/local/bin/was-log-offloader.sh >/dev/null 2>&1

EOF
chmod 644 /etc/cron.d/was-log-management

cat << 'EOF' > /etc/systemd/system/tomcat-log-s3-shutdown.service
[Unit]
Description=Flush Tomcat Logs to S3 on Shutdown
After=network-online.target
Before=tomcat.service
Wants=network-online.target
RequiresMountsFor=/var/log/tomcat

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
ExecStop=/usr/local/bin/was-log-offloader.sh --shutdown
TimeoutStopSec=90

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload && systemctl enable --now tomcat-log-s3-shutdown.service

# 7. Tomcat 서비스 기동 및 헬스체크
touch /var/log/tomcat/catalina.out
chown -R tomcat:tomcat /var/log/tomcat
systemctl enable --now tomcat

for ((i=1; i<=15; i++)); do
    [ "$(curl -s -o /dev/null -w "%{http_code}" http://localhost:8080/health.html || echo 000)" = "200" ] && { echo "[INFO] L7 헬스체크 성공"; break; }
    [ "$i" -eq 15 ] && { echo "[FATAL] Tomcat 엔진 헬스체크 실패"; tail -n 25 /var/log/tomcat/catalina* 2>/dev/null || true; exit 1; }
    sleep 2
done

for ((i=1; i<=20; i++)); do
    STATUS=$(curl -s -o /dev/null -w "%{http_code}" http://localhost:8080/petclinic/ || echo 000)
    [ "$STATUS" = "200" ] || [ "$STATUS" = "302" ] && { echo "[INFO] PetClinic 성공 (HTTP $STATUS)"; break; }
    [ "$i" -eq 20 ] && { echo "[FATAL] PetClinic 애플리케이션 헬스체크 실패"; tail -n 35 /var/log/tomcat/catalina* 2>/dev/null || true; exit 1; }
    sleep 3
done

# 7.1. JVM 힙 메모리 CloudWatch 1분 주기 실시간 수집 데몬 등록
cat << 'EOF' > /usr/local/bin/cw-jvm-monitor.sh
#!/bin/bash
set -u

# 톰캣 프로세스 PID 조회
PID=$(pgrep -f "org.apache.catalina.startup.Bootstrap" | head -n 1 || true)
[ -z "${PID}" ] && exit 0

# IMDSv2 토큰 및 인스턴스 메타데이터 조회
IMDS_TOKEN=$(curl -s -f -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || true)
if [ -n "${IMDS_TOKEN}" ]; then
    I_ID=$(curl -s -f -H "X-aws-ec2-metadata-token: ${IMDS_TOKEN}" http://169.254.169.254/latest/meta-data/instance-id 2>/dev/null || true)
    I_AZ=$(curl -s -f -H "X-aws-ec2-metadata-token: ${IMDS_TOKEN}" http://169.254.169.254/latest/meta-data/placement/availability-zone 2>/dev/null || true)
    REGION="${I_AZ%?}"
else
    I_ID="unknown"
    REGION="ap-northeast-2"
fi

[ -z "${REGION}" ] && REGION="ap-northeast-2"

# jstat 명령어로 힙 메모리(Eden + Survivor + Old) 실시간 추출 (MB 단위 계산)
# jstat 컬럼: S0U(3), S1U(4), EU(6), OU(8) / 단위: KB
GC_STAT=$(jstat -gc "${PID}" 2>/dev/null | tail -n 1 || true)
if [ -n "${GC_STAT}" ]; then
    HEAP_USED_MB=$(echo "${GC_STAT}" | awk '{printf "%.2f", ($3+$4+$6+$8)/1024}')
    HEAP_COMMITTED_MB=$(echo "${GC_STAT}" | awk '{printf "%.2f", ($1+$2+$5+$7)/1024}')

    if [ -n "${HEAP_USED_MB}" ] && [ "${I_ID}" != "unknown" ]; then
        aws cloudwatch put-metric-data \
            --namespace "WAS/JVM" \
            --metric-name "HeapMemoryUsedMB" \
            --dimensions InstanceId="${I_ID}" \
            --value "${HEAP_USED_MB}" \
            --unit Megabytes \
            --region "${REGION}" 2>/dev/null || true

        if [ -n "${HEAP_COMMITTED_MB}" ] && [ "$(awk -v c="${HEAP_COMMITTED_MB}" 'BEGIN {if (c > 0) print 1; else print 0}')" -eq 1 ]; then
            HEAP_PCT=$(awk -v u="${HEAP_USED_MB}" -v c="${HEAP_COMMITTED_MB}" 'BEGIN {printf "%.2f", (u/c)*100}')
            aws cloudwatch put-metric-data \
                --namespace "WAS/JVM" \
                --metric-name "HeapMemoryUsedPercent" \
                --dimensions InstanceId="${I_ID}" \
                --value "${HEAP_PCT}" \
                --unit Percent \
                --region "${REGION}" 2>/dev/null || true
        fi
    fi
fi
EOF

chmod 755 /usr/local/bin/cw-jvm-monitor.sh

# crontab에 1분 주기 수집 등록 및 최초 1회 즉시 실행
(crontab -l 2>/dev/null | grep -v "cw-jvm-monitor.sh" || true; echo "* * * * * /usr/local/bin/cw-jvm-monitor.sh >/dev/null 2>&1") | crontab -
/usr/local/bin/cw-jvm-monitor.sh 2>/dev/null || true
echo "[INFO] JVM 힙 메모리 CloudWatch 모니터링 데몬 등록 완료"

# 8. ASG Launching Lifecycle Hook 안전 완료 처리
ASG_NAME=$(aws autoscaling describe-auto-scaling-instances --instance-ids "${INSTANCE_ID}" --region "${AWS_REGION}" --query "AutoScalingInstances[0].AutoScalingGroupName" --output text 2>/dev/null || true)
if [ -n "${ASG_NAME}" ] && [ "${ASG_NAME}" != "None" ]; then
    aws autoscaling complete-lifecycle-action --lifecycle-hook-name "was-launch-hook" --auto-scaling-group-name "${ASG_NAME}" --lifecycle-action-result CONTINUE --instance-id "${INSTANCE_ID}" --region "${AWS_REGION}" 2>/dev/null || true
fi

echo "[INFO] WAS 프로비저닝 완료: $(date '+%F %T')"
