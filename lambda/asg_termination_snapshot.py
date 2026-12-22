import boto3
import json
import logging
from datetime import datetime

logger = logging.getLogger()
logger.setLevel(logging.INFO)

ec2 = boto3.client('ec2')
asg = boto3.client('autoscaling')

def lambda_handler(event, context):
    """
    ASG 인스턴스 종료 수명주기 이벤트 수신 시:
    1. 종료 사유(Cause)를 보고 단순 용량 축소(정상 Scale-in)인지, 비정상 장애(Unhealthy)인지 판별.
    2. 정상 Scale-in일 경우: 불필요한 스냅샷 생성을 건너뛰고 즉시 수명주기 훅 승인(CONTINUE).
    3. 비정상 장애(헬스체크 실패 등)일 경우: /dev/sdb 보조 로그 볼륨 스냅샷을 촬영하고 수명주기 훅 승인(CONTINUE).
    """
    logger.info(f"[INFO] 수신된 EventBridge 이벤트: {json.dumps(event)}")
    
    detail = event.get('detail', {})
    instance_id = detail.get('EC2InstanceId')
    lifecycle_hook_name = detail.get('LifecycleHookName')
    asg_name = detail.get('AutoScalingGroupName')
    lifecycle_action_token = detail.get('LifecycleActionToken')
    cause = detail.get('Cause') or ''

    if not instance_id:
        logger.error("[ERROR] 인스턴스 ID가 이벤트에 존재하지 않습니다.")
        return {'statusCode': 400, 'body': 'Missing instance ID'}

    logger.info(f"[INFO] 종료 대상 인스턴스 감지: {instance_id} (ASG: {asg_name})")
    logger.info(f"[INFO] 인스턴스 종료 사유(Cause): {cause}")

    # =========================================================================
    # Step 1. 종료 사유 분석 (정상 Scale-in vs 비정상 장애 판별)
    # =========================================================================
    unhealthy_keywords = [
        'health check failure',      # ELB/ALB 타깃그룹 헬스체크 실패
        'reported as unhealthy',     # 인스턴스 비정상 보고
        'status check',              # EC2 하드웨어/시스템 상태 검사 실패
        'terminated or stopped',     # 인스턴스가 임의로 정지/종료됨
        'failed',                    # 기타 장애 실패
        'unhealthy'                  # 비정상 상태 전반
    ]

    # EventBridge Lifecycle Action 페이로드에는 Cause 필드가 없으므로,
    # ASG describe_scaling_activities API를 호출하여 실제 인스턴스 종료 사유를 실시간 조회
    if not cause and asg_name:
        try:
            activities = asg.describe_scaling_activities(
                AutoScalingGroupName=asg_name,
                MaxRecords=10
            ).get('Activities', [])
            for act in activities:
                act_cause = act.get('Cause', '')
                act_desc = act.get('Description', '')
                if instance_id in act_desc or instance_id in act_cause:
                    cause = act_cause
                    logger.info(f"[INFO] ASG Scaling Activities에서 실시간 종료 사유 조회 완료: {cause}")
                    break
        except Exception as e:
            logger.warning(f"[WARN] ASG describe_scaling_activities 호출 실패 (IAM 권한 확인 필요): {str(e)}")

    # 인스턴스의 Auto Scaling 헬스 상태(HealthStatus)도 교차 검증
    is_unhealthy = False
    if not cause:
        try:
            asg_insts = asg.describe_auto_scaling_instances(InstanceIds=[instance_id]).get('AutoScalingInstances', [])
            if asg_insts:
                health_status = asg_insts[0].get('HealthStatus', '')
                logger.info(f"[INFO] 인스턴스 {instance_id} ASG HealthStatus: {health_status}")
                if health_status == 'UNHEALTHY':
                    is_unhealthy = True
                    cause = f"Instance {instance_id} was marked as UNHEALTHY in ASG"
        except Exception as e:
            logger.warning(f"[WARN] ASG describe_auto_scaling_instances 호출 실패: {str(e)}")

    if not is_unhealthy:
        cause_lower = cause.lower() if cause else ''
        is_unhealthy = any(keyword in cause_lower for keyword in unhealthy_keywords)

    try:
        if not is_unhealthy:
            logger.info(
                f"[INFO] 정상적인 ASG 용량 축소(Scale-in) 감지 "
                f"(사유: {cause[:80]}...) -> 불필요한 스냅샷 생성을 건너뜁니다."
            )
        else:
            logger.warning(
                f"[WARN] 비정상 인스턴스 장애 축출 감지! "
                f"원인 조사를 위해 /dev/sdb 로그 볼륨 스냅샷 촬영을 시작합니다. (사유: {cause})"
            )

            # 1. 인스턴스에 부착된 EBS 볼륨 직접 조회
            vols_res = ec2.describe_volumes(
                Filters=[{'Name': 'attachment.instance-id', 'Values': [instance_id]}]
            )
            volumes = vols_res.get('Volumes', [])
            logger.info(f"[INFO] 인스턴스 {instance_id} 부착 볼륨 ({len(volumes)}개): "
                        f"{[{'VolumeId': v['VolumeId'], 'Size': v['Size'], 'Device': v.get('Attachments', [{}])[0].get('Device')} for v in volumes]}")

            target_volume_id = None

            # 1-1. 우선순위 1: 시작 템플릿 매핑 장치명인 /dev/sdb (또는 sdb) 탐색
            for v in volumes:
                for att in v.get('Attachments', []):
                    dev = att.get('Device', '')
                    if dev in ['/dev/sdb', 'sdb']:
                        target_volume_id = v['VolumeId']
                        logger.info(f"[INFO] /dev/sdb 보조 로그 볼륨 식별 완료: {target_volume_id} (크기: {v.get('Size')}GB)")
                        break
                if target_volume_id:
                    break

            # 1-2. 우선순위 2: 루트 장치(/dev/xvda, /dev/sda1)가 아닌 다른 보조 볼륨 탐색
            if not target_volume_id and len(volumes) > 1:
                for v in volumes:
                    for att in v.get('Attachments', []):
                        dev = att.get('Device', '')
                        if dev not in ['/dev/xvda', '/dev/sda1', 'xvda', 'sda1']:
                            target_volume_id = v['VolumeId']
                            logger.info(f"[INFO] 보조 데이터 볼륨 식별 완료: {target_volume_id} (장치명: {dev}, 크기: {v.get('Size')}GB)")
                            break
                    if target_volume_id:
                        break

            # 1-3. 폴백: describe_instances API를 통한 BlockDeviceMappings 재확인
            if not target_volume_id:
                res = ec2.describe_instances(InstanceIds=[instance_id])
                reservations = res.get('Reservations', [])
                if reservations:
                    block_devices = reservations[0]['Instances'][0].get('BlockDeviceMappings', [])
                    for bdm in block_devices:
                        dev_name = bdm.get('DeviceName', '')
                        if dev_name in ['/dev/sdb', 'sdb'] or dev_name not in ['/dev/sda1', '/dev/xvda']:
                            target_volume_id = bdm.get('Ebs', {}).get('VolumeId')
                            if target_volume_id:
                                logger.info(f"[INFO] describe_instances 폴백 볼륨 식별: {target_volume_id} (장치명: {dev_name})")
                                break

            now_str = datetime.now().strftime('%Y%m%d-%H%M%S')

            if target_volume_id:
                logger.info(f"[INFO] 장애 로그 볼륨 발견: {target_volume_id} -> 자동 스냅샷 생성 요청...")
                
                # 2. 볼륨 스냅샷 즉시 촬영 (사유 태그 추가)
                snap = ec2.create_snapshot(
                    VolumeId=target_volume_id,
                    Description=f"Unhealthy Post-Mortem snapshot for {instance_id} at {now_str} (Cause: {cause[:100]})",
                    TagSpecifications=[
                        {
                            'ResourceType': 'snapshot',
                            'Tags': [
                                {'Key': 'Name', 'Value': f"core-prd-snap-was-unhealthy-{instance_id}-{now_str}"},
                                {'Key': 'SourceInstanceId', 'Value': instance_id},
                                {'Key': 'SourceVolumeId', 'Value': target_volume_id},
                                {'Key': 'AutoCreatedBy', 'Value': 'Lambda-EventBridge-ASG'},
                                {'Key': 'TerminationType', 'Value': 'Unhealthy'},
                                {'Key': 'Environment', 'Value': 'prd'},
                                {'Key': 'Project', 'Value': 'vetcore'}
                            ]
                        }
                    ]
                )
                logger.info(f"[INFO] 장애 스냅샷 생성 요청 성공: SnapshotId={snap['SnapshotId']}")
            else:
                logger.warning(f"[WARN] 인스턴스 {instance_id}에서 보조 볼륨을 찾지 못했습니다. 루트 볼륨만 존재함.")

    except Exception as e:
        logger.error(f"[ERROR] 스냅샷 처리 중 예외 발생: {str(e)}")

    finally:
        # 3. 수명주기 훅이 걸려있는 경우, 항상 인스턴스 종료 승인(CONTINUE) 발송 (토큰 누락 방어)
        if lifecycle_hook_name and asg_name:
            try:
                logger.info(f"[INFO] ASG 수명주기 훅 완료 신호(CONTINUE) 발송: {lifecycle_hook_name}")
                params = {
                    'LifecycleHookName': lifecycle_hook_name,
                    'AutoScalingGroupName': asg_name,
                    'LifecycleActionResult': 'CONTINUE'
                }
                if lifecycle_action_token:
                    params['LifecycleActionToken'] = lifecycle_action_token
                if instance_id:
                    params['InstanceId'] = instance_id

                asg.complete_lifecycle_action(**params)
                logger.info("[INFO] ASG CONTINUE 신호 발송 완료")
            except Exception as hook_err:
                logger.error(f"[ERROR] 수명주기 훅 완료 신호 발송 실패: {str(hook_err)}")

    return {
        'statusCode': 200,
        'body': f"Lifecycle process completed for instance {instance_id} (Unhealthy={is_unhealthy})"
    }
