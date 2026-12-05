# 0091. Karpenter controller request 250m CPU, giữ limit 1 CPU, để DaemonSet của nền tảng có chỗ trên node `system`

- Trạng thái: Chấp nhận
- Ngày: 2026-12-05
- Người quyết: người học (chọn hạ request CPU của Karpenter, không tăng cỡ hay số node), AI đề xuất con số và cách theo dõi

## Bối cảnh và vấn đề

- Ở cả hai buổi stg trên EKS, agent GuardDuty Runtime Monitoring (DaemonSet của add-on `aws-guardduty-agent`) chỉ sẵn sàng 4/6 pod,
  coverage `UNHEALTHY` (`Insufficient cpu`): hai node không có Runtime Monitoring. Nhật ký buổi đầu chỉ ghi "node Karpenter đầy CPU",
  không nêu node group.
- Buổi thứ hai chẩn đoán: hai pod `Pending` ghim hai node `system` (`m7g.large`, allocatable 1930m CPU). Đã có PriorityClass
  `aws-guardduty-agent.priorityclass-high` (100000000, `PreemptLowerPriority`) mà vẫn `Preemption is not helpful`: hai node có request
  1920m và 1930m; pod `system-node-critical`, `system-cluster-critical` (priority cao hơn agent, không đẩy ra được) chiếm ~1790m mỗi
  node, pod priority thấp hơn chỉ giữ 130–150m, không đủ 200m của agent.
- Trong 1790m đó, Karpenter controller request 1 CPU mỗi replica (requests = limits như lệnh cài của install guide,
  [0056](0056-eks-platform-ha.md) §1), mỗi node `system` một replica. Đo bằng `kubectl top` lúc chạy tải k6: leader 22m CPU,
  155Mi; standby 1m, 32Mi. Chỉ leader làm việc (leader election), nên ~1 CPU mỗi node được giữ mà không dùng.
- Nhóm `system` có số node bằng số AZ (stg 2, prd 3), cùng loại máy, cùng `base/` của `svp-gitops`: prd có cùng tải mỗi node, chỉ chưa
  chạy buổi nào. Nhật ký hai buổi, bảng pod: [phụ lục](appendix/0091-karpenter-request-below-limit.md#chẩn-đoán-ở-hai-buổi-stg).

## Yếu tố quyết định

- Mọi DaemonSet của nền tảng (agent GuardDuty và cái thêm sau) chạy đủ trên mọi node `system`, ở cả hai env.
- Không thêm giờ EC2: nhóm `system` chạy on-demand cả ở stg, mọi giờ của buổi.
- Controller vẫn đủ CPU lúc scale gấp (nhiều NodeClaim cùng lúc, gián đoạn Spot), và có metric cho biết khi nào không đủ.
- Ranh giới giữ được bằng kiểm offline, không chờ buổi cloud mới thấy.

## Phương án đã cân nhắc

- **Hướng 1, hạ request CPU của Karpenter, giữ limit:** không tốn thêm; lệch install guide; controller chỉ chắc phần request khi
  node đầy CPU.
- Hướng 2a, nâng nhóm `system` lên `m7g.xlarge` (4 vCPU): thêm ~$0,102/giờ mỗi node (stg +$0,204/giờ, prd +$0,306/giờ, giá on-demand
  Singapore ở phụ lục); giữ requests = limits.
- Hướng 2b, thêm node `system`: +$0,102/giờ mỗi env, nhưng không chữa: DaemonSet cần chỗ trên **mọi** node, node đang giữ một
  replica Karpenter vẫn ở 1990m trên 1930m (bảng tải ở phụ lục).
- Giữ requests = limits, chấp nhận thiếu agent: hai node không có Runtime Monitoring, coverage `UNHEALTHY` mỗi buổi; trái mục đích của
  GuardDuty.

## Kết quả quyết định

Chọn hướng 1: đạt cả bốn yếu tố, giá là lệch một khuyến nghị cài đặt mà số đo cho thấy rộng hơn nhu cầu nhiều lần.

1. **Request Karpenter.** Mỗi replica `requests {cpu: 250m, memory: 1Gi}`, `limits {cpu: "1", memory: 1Gi}`, hai replica, lịch của chart
   giữ nguyên. 250m ≈ 10 lần mức leader đo được, chừa chỗ cho đợt scale. Áp cho mọi env chạy `base/` (stg, prd).
2. **Memory giữ request = limit.** Memory không nén được: pod vượt request là ứng viên bị kubelet đuổi đầu tiên khi node thiếu memory.
   Node `system` không thiếu memory (tải không nhường được 2594Mi trên 6627Mi allocatable, ~39 %), nên hạ không được gì.
3. **Lệch install guide.** Lệnh cài ở trang getting started của Karpenter v1.15.1 đặt requests = limits = 1 CPU, 1Gi; values của chart để
   trống `controller.resources` và chỉ gợi ý cùng số trong comment. Đó là cỡ chung cho mọi cluster, không phải số đo; ở đây request là
   CPU node `system` bị giữ thật.
4. **Ranh giới offline.** Tải không nhường được của một node `system` (DaemonSet, Karpenter, pod priority ≥ agent) phải ≤ allocatable của
   loại máy. Phép kiểm `deploy/ci/system-node-check.sh` tính trên render `eks` mỗi env cùng
   [`deploy/ci/system-node.json`](../../deploy/ci/system-node.json) (loại máy, allocatable, số node, request của pod add-on EKS, nguồn mỗi
   số); `gitops-check.sh` gọi nó, nên `make helm-check` và `gitops-ok` đỏ khi vượt. Số mỗi node: output của phép kiểm, không chép vào đây.
5. **Theo dõi controller.** Ba tín hiệu của container `controller` (namespace `kube-system`, pod `karpenter-*`) và của Karpenter:
   - Dùng CPU so với request: `rate(container_cpu_usage_seconds_total[5m])` của leader.
   - Throttle CFS (chạm limit 1 CPU): `rate(container_cpu_cfs_throttled_periods_total[5m]) / rate(container_cpu_cfs_periods_total[5m])`.
   - Độ trễ quyết định của Karpenter: `karpenter_pods_scheduling_decision_duration_seconds` (từ lúc thấy pod tới lần thử schedule đầu)
     và `karpenter_scheduler_scheduling_duration_seconds` (một lượt mô phỏng scheduling), p99.

   Cách đọc trong buổi (metric Karpenter chưa vào AMP: `serviceMonitor` của chart tắt): phụ lục.

### Hệ quả

- Tốt: agent GuardDuty có chỗ trên mọi node `system` (dư ~690m mỗi node sau agent); không thêm giờ EC2; ranh giới kiểm trên mọi PR của
  `svp-gitops` và repo code, lỗi cùng loại lộ trước buổi.
- Xấu:
  - Khi node `system` đầy CPU, controller chỉ chắc 250m; phần tới 1 CPU lấy từ CPU rảnh của node. Đợt scale gấp trên node bận có thể chậm
    hơn trước. Limit không đổi nên trần CFS, tức throttle, như cũ.
  - QoS của pod từ Guaranteed thành Burstable: khi node hết memory, OOM killer chọn nó trước pod Guaranteed (`oom_score_adj` ~875 thay vì
    −997); memory dùng thật ~155Mi so với request 1Gi nên ít khả năng.
  - Lệch install guide: nâng chart Karpenter thì đọc lại khuyến nghị sizing của bản mới.
  - Mỗi lần nâng `addon_version`, đổi loại máy hay số AZ của nhóm `system`, bảng add-on phải sửa cùng đợt, không thì phép kiểm tính
    trên số cũ (bước ở runbook `eks-upgrade.md` của `svp-infra`).
- Xem lại khi:
  - CPU của leader trên 250m trung bình 15 phút trong một buổi: nâng request, đọc lại phép kiểm.
  - Tỉ lệ throttle của leader quá 25 % trong cửa sổ 5 phút: 1 CPU không đủ cho đợt scale, xét limit.
  - p99 của hai metric độ trễ ở đợt scale của buổi quá gấp đôi mốc đo ở buổi stg đầu tiên sau quyết định này.
  - Một DaemonSet hay controller priority cao mới làm tải không nhường được vượt 80 % allocatable (mốc của 0056).

## Xác nhận

- Kiểm offline, 2026-12-05: `make helm-check` ra `ok    system node of stg on eks: … CPU 1240m of 1930m, memory 2594Mi of 6627Mi …`,
  prd cùng số trên 3 node; bản chép `svp-gitops` với request `"1"` đỏ ở cả hai env, CPU 1990m trên 1930m, Karpenter đứng đầu năm pod.
- Chưa kiểm: buổi stg kế tiếp đo coverage GuardDuty `HEALTHY`, DaemonSet agent 6/6 sẵn sàng; khối `Allocated resources` của node `system`
  so với output phép kiểm; dùng CPU, throttle và độ trễ của Karpenter trong thang k6 (mốc cho mục "Xem lại khi").

## Hiện thực ở

- `svp-gitops`: `base/karpenter.yaml` (`controller.resources`, mục 1–2), `docs/components.md` mục Karpenter.
- Repo này: `deploy/ci/system-node-check.sh`, `deploy/ci/system-node.json` (**Bảng add-on**), `deploy/ci/gitops-check.sh` (gọi phép
  kiểm), test `deploy/ci/testdata/system-node/`, `docs/reference/ci.md` (mục `gitops-check.sh`, `values-check.sh` và policy Kyverno,
  phần "Bước 4, node `system`").
- `svp-infra`: `docs/handbook/10-eks.md` (nhóm `system`, priority của agent), `docs/runbooks/eks-upgrade.md` (sửa **Bảng add-on**),
  `docs/runbooks/session-stg-check-platform.md` (đo request node `system`).

## Nguồn

Đọc 2026-12-05; đủ nguồn, dòng và giá ở phụ lục.

- Karpenter v1.15.1, lệnh cài: <https://karpenter.sh/docs/getting-started/getting-started-with-karpenter/>; metric:
  <https://karpenter.sh/docs/reference/metrics/>
- Kubernetes, Pod Quality of Service Classes: <https://kubernetes.io/docs/concepts/workloads/pods/pod-qos/>
- Kubernetes, Node-pressure Eviction: <https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/>

## Thông tin thêm

Phụ lục: [`appendix/0091-karpenter-request-below-limit.md`](appendix/0091-karpenter-request-below-limit.md) (chẩn đoán hai buổi, bảng tải
node `system`, giá, cách đọc metric, nguồn kèm dòng).
