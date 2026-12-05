# Phụ lục ADR-0091: Karpenter controller request 250m CPU, giữ limit 1 CPU, để DaemonSet của nền tảng có chỗ trên node `system`

Phụ lục của [ADR-0091](../0091-karpenter-request-below-limit.md): chẩn đoán ở hai buổi stg, bảng tải node `system` sau quyết định, giá của
các phương án, cách đọc metric của controller trong buổi và nguồn kèm dòng. Đây là lịch sử, nên giữ ngày và giờ UTC của lúc đo.

## Chẩn đoán ở hai buổi stg

| Buổi | Giờ (UTC) | Đọc được |
| --- | --- | --- |
| 2026-11-24 | ~13:04 | Add-on `aws-guardduty-agent` `DEGRADED`, DaemonSet 4/6 Ready, coverage `UNHEALTHY`, `Insufficient cpu … preemptionPolicy=Never`: PriorityClass mặc định của add-on không đẩy pod nào ra. Sau buổi, add-on chuyển sang `aws-guardduty-agent.priorityclass-high` |
| 2026-12-05 | 04:32 | Add-on v1.17.3 `DEGRADED`, DaemonSet 4/6, coverage `UNHEALTHY`, `InsufficientNumberOfReplicas … 1 Insufficient cpu … Preemption is not helpful` dù đã có PriorityClass high |
| 2026-12-05 | 04:34 | Hai pod agent `Pending`, mỗi pod ghim một node nhóm `system` (`m7g.large`, allocatable 1930m). Request trên hai node: 1920m và 1930m (99–100 %). Pod priority ≥ 2e9 (`system-node-critical`, `system-cluster-critical`) ~1790m mỗi node, trong đó Karpenter 1 CPU mỗi replica; pod priority 0 chỉ 130–150m, không đủ 200m của agent |
| 2026-12-05 | 04:48 | Đọc lại coverage: vẫn `UNHEALTHY`, cùng lý do. `kubectl top` Karpenter lúc k6 bậc 1 chạy: leader 22m CPU, 155Mi; standby 1m, 32Mi |
| 2026-12-05 | 04:55 | Người học chọn hạ request CPU của Karpenter, giữ limit; không tăng cỡ hay số node |

Preemption chỉ giúp khi đẩy hết pod priority thấp hơn ra thì pod chờ vừa node. Ở đây phần pod priority thấp hơn (130–150m) nhỏ hơn 200m của
agent, nên scheduler báo `Preemption is not helpful` và không đẩy gì.

## Bảng tải node `system`

Output của `deploy/ci/system-node-check.sh` (bản chép tạm in từng dòng tải), chạy 2026-12-05 bởi `deploy/ci/gitops-check.sh --worktree`
trên `svp-gitops` có request 250m. Mỗi dòng là request mỗi node: DaemonSet một pod; Karpenter một replica mỗi node (anti-affinity theo
hostname); Deployment priority ≥ agent thì ⌈replica / số node⌉ pod. stg (2 node) và prd (3 node) ra cùng số.

| Pod | Nguồn | CPU | Memory |
| --- | --- | --- | --- |
| Karpenter controller | render `karpenter` | 250m | 1024Mi |
| Agent GuardDuty (DaemonSet) | add-on | 200m | 256Mi |
| ztunnel (DaemonSet) | render `ztunnel` | 200m | 512Mi |
| CoreDNS | add-on | 100m | 70Mi |
| kube-proxy (DaemonSet) | add-on | 100m | 0 |
| metrics-server | add-on | 100m | 200Mi |
| istio-cni-node (DaemonSet) | render `istio-cni` | 100m | 100Mi |
| EBS CSI controller | add-on | 60m | 232Mi |
| aws-node (DaemonSet) | add-on | 50m | 0 |
| AWS Load Balancer Controller | render `aws-load-balancer-controller` | 50m | 96Mi |
| EBS CSI node (DaemonSet) | add-on | 30m | 104Mi |
| eks-pod-identity-agent (DaemonSet) | add-on | 0 | 0 |
| **Cộng** | | **1240m / 1930m (64 %)** | **2594Mi / 6627Mi (39 %)** |

Cùng phép kiểm trên bản chép `svp-gitops` đặt lại request `"1"`: `FAIL  system node of stg on eks: … CPU 1990m of 1930m`, prd cũng đỏ; năm
pod góp nhiều CPU nhất: Karpenter 1000m, agent GuardDuty 200m, ztunnel 200m, CoreDNS 100m, kube-proxy 100m. Tổng không tính agent
(1790m) khớp số đo ở buổi 2026-12-05 04:34Z.

Thêm một node `system` (hướng 2b) không đổi bảng này cho node đang giữ một replica Karpenter: DaemonSet có mặt trên mọi node, Karpenter
vẫn một replica mỗi node, nên hai node đó vẫn ở 1990m với request 1 CPU.

## Giá

On-demand Linux, Asia Pacific (Singapore), dữ liệu của trang giá EC2 phát hành 2026-12-03 [N5]:

| Loại | vCPU, memory | $/giờ |
| --- | --- | --- |
| `m7g.large` | 2, 8 GiB | 0,102 |
| `m7g.xlarge` | 4, 16 GiB | 0,204 |

| Phương án | stg (2 node) | prd (3 node) |
| --- | --- | --- |
| Hướng 1, hạ request | +0 | +0 |
| Hướng 2a, nhóm `system` lên `m7g.xlarge` | +$0,204/giờ | +$0,306/giờ |
| Hướng 2b, thêm một node `system` | +$0,102/giờ (không chữa) | +$0,102/giờ (không chữa) |

## Cách đọc metric của controller trong buổi

Chỉ đọc, tunnel mở; prd thay `anhnv-stg`, `svp-stg` bằng `anhnv-prd`, `svp-prd`. Leader là pod `karpenter-*` có CPU cao hơn ở `kubectl top`.

```sh
AWS_PROFILE=anhnv-stg kubectl --context svp-stg -n kube-system top pod -l app.kubernetes.io/name=karpenter --containers
AWS_PROFILE=anhnv-stg kubectl --context svp-stg -n kube-system get pod -l app.kubernetes.io/name=karpenter -o wide
```

Throttle CFS: cAdvisor của kubelet trên node chạy leader, đọc hai lần cách nhau 5 phút trong lúc scale (thang k6), tỉ lệ = hiệu
`container_cpu_cfs_throttled_periods_total` / hiệu `container_cpu_cfs_periods_total`:

```sh
AWS_PROFILE=anhnv-stg kubectl --context svp-stg get --raw /api/v1/nodes/<node của leader>/proxy/metrics/cadvisor \
  | grep -E '^container_cpu_(cfs_periods_total|cfs_throttled_periods_total|usage_seconds_total)\{.*container="controller".*pod="karpenter-'
```

Trên Prometheus có metric cAdvisor của node, cùng tỉ lệ là
`sum(rate(container_cpu_cfs_throttled_periods_total{namespace="kube-system",container="controller",pod=~"karpenter-.*"}[5m])) /
sum(rate(container_cpu_cfs_periods_total{namespace="kube-system",container="controller",pod=~"karpenter-.*"}[5m]))`.

Độ trễ của Karpenter: cổng `http-metrics` (8080) của pod leader qua API server; histogram, so bucket `le` của hai metric với mốc buổi trước:

```sh
AWS_PROFILE=anhnv-stg kubectl --context svp-stg get --raw '/api/v1/namespaces/kube-system/pods/<pod leader>:8080/proxy/metrics' \
  | grep -E '^karpenter_(pods_scheduling_decision_duration_seconds|scheduler_scheduling_duration_seconds)_(bucket|count|sum)'
```

## Nguồn

Đọc 2026-12-05.

- [N1] Karpenter v1.15.1, getting started, lệnh cài (`scripts/step08-apply-helm-chart.sh` dòng 8–11: `controller.resources.requests.cpu=1`,
  `requests.memory=1Gi`, `limits.cpu=1`, `limits.memory=1Gi`): file
  `website/content/en/docs/getting-started/getting-started-with-karpenter/scripts/step08-apply-helm-chart.sh` ở tag `v1.15.1` của
  <https://github.com/aws/karpenter-provider-aws>; trang: <https://karpenter.sh/docs/getting-started/getting-started-with-karpenter/>
- [N2] Karpenter chart values v1.15.1, `controller.resources: {}` và gợi ý trong comment (dòng 144–155), `priorityClassName:
  system-cluster-critical` (dòng 69), `serviceMonitor.enabled: false` (dòng 28–30):
  <https://github.com/aws/karpenter-provider-aws/blob/v1.15.1/charts/karpenter/values.yaml>
- [N3] Karpenter v1.15.1, Metrics: `karpenter_pods_scheduling_decision_duration_seconds` ("The time it takes for Karpenter to first try to
  schedule a pod after it's been seen", ALPHA), `karpenter_scheduler_scheduling_duration_seconds` ("Duration of scheduling simulations used
  for deprovisioning and provisioning in seconds", STABLE):
  <https://github.com/aws/karpenter-provider-aws/blob/v1.15.1/website/content/en/docs/reference/metrics.md>
- [N4] Kubernetes, Node-pressure Eviction: thứ tự đuổi pod (usage vượt request, rồi priority) và bảng `oom_score_adj` (Guaranteed −997,
  Burstable `min(max(2, 1000 − 1000 × memoryRequestBytes / machineMemoryCapacityBytes), 999)`, tức ~875 với 1Gi trên node 8 GiB; −997 chỉ
  thêm cho `system-node-critical`, Karpenter là `system-cluster-critical`):
  <https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/>; QoS:
  <https://kubernetes.io/docs/concepts/workloads/pods/pod-qos/>
- [N5] Amazon EC2 On-Demand pricing: <https://aws.amazon.com/ec2/pricing/on-demand/>; dữ liệu trang đọc (`hawkFilePublicationDate`
  2026-12-03T19:01:39Z): file `ec2-ondemand-without-sec-sel/Asia%20Pacific%20(Singapore)/Linux/index.json` dưới
  `https://b0.p.awsstatic.com/pricing/2.0/meteredUnitMaps/ec2/USD/current/`
- [N6] Allocatable của `m7g.large` theo reserve của AMI EKS AL2023: phụ lục
  [ADR-0056](0056-eks-platform-ha.md#3-nhóm-node-hệ-thống-bảng-tính) §3, [N17] của nó.
