# 0090. Tách policy image thành ba ImageValidatingPolicy `-sig`, `-vuln`, `-prov`, webhook riêng gọi song song, Kyverno v1.19.2

- Trạng thái: Chấp nhận
- Ngày: 2026-12-05
- Người quyết: người học (duyệt), AI (đề xuất)

## Bối cảnh và vấn đề

- Trên k3d, pod đầu của mỗi digest bị webhook của policy `svp-images` (`failurePolicy: Fail`, hạn 30 s) từ chối: ReplicaSet ghi
  `FailedCreate … context deadline exceeded`, thử lại và qua khi cache của Kyverno đã có kết quả. Cache giữ 60 phút, khoá theo chuỗi
  image và mất khi pod admission controller restart, nên lỗi lặp lại sau mỗi lần Kyverno restart (KEDA nâng `media-worker` ngay sau đó).
- Một lần xác minh lạnh với Kyverno v1.19.1 mất 40–46 s trong admission controller, kể cả khi cluster rảnh. Policy chạy ba phép xác minh
  nối tiếp (chữ ký, `vuln`, provenance), mỗi phép đọc lại mọi bundle của digest từ GHCR. GHCR không có referrers API nên mỗi lượt đọc đi
  qua tag dự phòng, mỗi request ~0,3 s từ máy lab. CPU không phải nguyên nhân: mỗi lần lạnh tốn ~1 CPU-giây, Kyverno chủ yếu chờ mạng.
- [0040](0040-sigstore-bundle-actions-attest.md) mục 6 đặt ngưỡng: lần xác minh không cache tối đa 20 s (hai phần ba hạn webhook, chừa chỗ
  cho GHCR chậm), và thứ tự thử: Kyverno v1.19.2, ít bundle hơn, định dạng cũ. Chẩn đoán và số đo:
  [phụ lục](appendix/0090-image-policy-split.md).

## Yếu tố quyết định

- Giữ `failurePolicy: Fail` trên đường GitOps và nghĩa của mọi phép kiểm (mười phép, identity theo nguồn, message).
- Lần xác minh lạnh tối đa 20 s ở mọi image đo, đo từ máy lab tới GHCR (đường k3d, xa registry nhất).
- Thay đổi Kyverno nhỏ nhất; không phát hành lại image; không nhánh theo môi trường.

## Phương án đã cân nhắc

- K. Lên Kyverno v1.19.2 hay v1.20.0, policy giữ nguyên: ít lượt đọc bundle hơn, CLI lạnh 26–28 s, vẫn trên ngưỡng.
- P. K, và tách `svp-images` thành ba policy, mỗi policy một webhook: API server gọi song song, CLI lạnh 13,5–14,1 s, giữ mọi phép;
  mỗi lần tạo pod ba lời gọi webhook.
- S. K, và bỏ phép chữ ký riêng (ở định dạng bundle attestation đúng identity đã tính là chữ ký): CLI 19,5–20,5 s, sát ngưỡng,
  đổi nghĩa phép 2.
- L. Phát hành lại ở định dạng cũ ([0027](0027-slsa-build-provenance.md) đứng): spike 14–16 s; revert 0040 ở hai repo, mất Build L2.
- Chấp nhận (chỉ K, ghi vào tutorial): pod đầu của mỗi digest, và mọi image sau một lần Kyverno restart, bị từ chối một lần.
- Tăng `timeoutSeconds`: 30 s đã là trần của Kubernetes.
- Thêm CPU cho admission controller: không chữa, thời gian là chờ mạng.
- `failurePolicy: Ignore`: Kyverno chậm hay chết thì image chưa kiểm vào `svp`, mất SC-1 của threat model.
- Pod hay Job làm ấm cache: cache mất khi restart; thêm workload chỉ để né một lỗi chậm.
- Registry mirror riêng cho k3d: nhánh theo chế độ, k3d thôi đi cùng đường với stg.

## Kết quả quyết định

Chọn P trên Kyverno v1.19.2: phương án đầu tiên theo thứ tự K, P, S, L đạt ngưỡng ở mọi image đo; giữ nghĩa mọi phép; phía Kyverno chỉ
đổi digest image cho khớp chart 3.9.2 đã ghim.

1. **Ba policy.** Chart `svp-policy` render `<name>-sig` (phép 1 prefix và digest, phép 2 chữ ký), `<name>-vuln` (attestation `vuln`, hai
   nền tảng, không CRITICAL, tuổi) và `<name>-prov` (bốn phép provenance, chỉ khi `requireProvenance`); `<name>` là value `name`, mặc định
   `svp-images`. Phần spec chung (mode, `failurePolicy`, `webhookConfiguration.timeoutSeconds: 30`, `matchConstraints`,
   `matchImageReferences`, `validationConfigurations`, `credentials`, `attestors`) giống nhau từng dòng; mỗi phép nằm ở đúng một policy.
2. **Webhook riêng, gọi song song.** Kyverno cho mỗi ImageValidatingPolicy có `webhookConfiguration.timeoutSeconds` một webhook riêng,
   `ivpol.validate.kyverno.svc-<fail|ignore>-finegrained-<policy>`, path mang tên policy, handler chỉ đánh giá policy đó. API server gọi
   mọi webhook validating khớp request song song, mỗi webhook hạn 30 s riêng. Thời gian admission là của policy chậm nhất, không phải tổng.
3. **Kyverno v1.19.2.** Bốn image Kyverno của `base/kyverno.yaml` (`svp-gitops`) và `KYVERNO_CLI_IMAGE` ghim `v1.19.2@<digest index>`,
   khớp appVersion của chart 3.9.2. v1.20.0 (chart 3.10.0) do Renovate đưa lên sau, qua drill như mọi bản Kyverno; P trên v1.20.0 cũng đạt.
4. **Script theo tập policy.** `install.sh` đọc tên policy từ manifest của release; `image_policy_ready`, drill chuỗi cung ứng và bước
   `admission-metrics.sh` làm việc với tập `<name>-*`; provenance được kiểm khi và chỉ khi có `<name>-prov`.

### Hệ quả

- Tốt: xác minh lạnh trên k3d dưới ngưỡng, không còn FailedCreate vì timeout; mọi phép giữ nghĩa và message; không phát hành lại.
- Xấu:
  - Mỗi lần tạo pod ở `svp` có ba lời gọi webhook, ba review của Kyverno; mỗi review lạnh tốn ~1 CPU-giây.
  - Pod hỏng nhiều phép nhận message của lời từ chối đến trước (API server trả về lỗi đầu tiên), không còn theo thứ tự phép. Drill nhận
    mọi message hợp lệ; ca cần đúng một phép chạy dưới bản sao tạm không có policy kia: (b), (h), (i) với `-sig` một mình, (c) không
    `-prov`; ca (l) kiểm trước bằng cosign.
  - Cache của v1.19.2 khoá theo policy: ba mục riêng mỗi image, mất khi policy đổi `resourceVersion` hay pod restart.
  - Phần cố định của một lần lạnh (TUF, khởi tạo, lượt đọc bundle chung) lặp lại trong từng policy; P giảm tổng thời gian chờ, không
    giảm số request tới GHCR.
  - Tên policy và webhook đổi: runbook, tutorial, drill, phép đo của buổi stg theo tên mới.
- Xem lại khi: lần lạnh đo trên k3d hay stg vượt 20 s; lên Kyverno v1.20.0 (đánh giá các ImageValidatingPolicy của một request song
  song, cache chung theo image và attestor: xét gộp lại một policy); GHCR có referrers API; số bundle mỗi digest tăng.

## Xác nhận

- Kyverno CLI ngoài cluster, mỗi lần một container mới không cache, 2026-12-05 từ máy lab: một policy v1.19.2 trung vị 25,9–27,4 s;
  ba policy chạy song song trung vị 13,5–14,1 s, lần chậm nhất 15,8 s.
- k3d đường dev, Kyverno v1.19.2, policy như stg (Enforce, `requireProvenance`), 2026-12-05 03:30–03:35Z: ba vòng restart admission
  controller, ba image mỗi vòng; trung vị lạnh 10,9–15,9 s, lớn nhất 17,7 s (image đầu sau restart), ấm 1,6–1,8 s; không Event timeout
  của webhook; API server 54 lời gọi, không lời gọi nào quá 25 s. Drill chuỗi cung ứng cùng cluster: 12/12 test qua.
- Chưa kiểm: stg trên EKS (ECR cùng region), phép đo chỉ đọc ở runbook buổi stg
  [`session-stg-check-platform.md`](https://github.com/anhnvcoder/svp-infra/blob/main/docs/runbooks/session-stg-check-platform.md) của
  `svp-infra`; ca (l) với `-prov` trên cluster (đường dev không bật provenance); ca (c), (f) trên cluster: SKIP ở lượt đo, (c) vì thiếu
  `SUPPLYCHAIN_VULNERABLE`, (f) vì đường dev không chạy image GHCR đã ký.

## Hiện thực ở

Repo `svp-backend` (đường dẫn từ gốc repo):

- `deploy/helm/svp-policy/templates/imagevalidatingpolicy.yaml`, `values.yaml`, `Chart.yaml` (mục 1, 2); test
  `deploy/ci/svp-policy-test.sh` (job `config` của `.github/workflows/ci.yml`), `deploy/ci/registry-mirror-test.sh`,
  `deploy/ci/sources-test.sh`.
- `Makefile` (`KYVERNO_CLI_IMAGE`, mục 3).
- `deploy/k8s/install.sh`, `deploy/k8s/lib.sh`, `deploy/k8s/drills/supplychain/`, `deploy/ci/verify-steps/admission-metrics.sh` và test
  của nó (mục 4).

Repo `svp-gitops`: `base/kyverno.yaml` (mục 3), `renovate.json` (drill trước khi merge một bản Kyverno), `docs/components.md`.

## Nguồn

Đọc ngày 2026-12-05; dòng và trích dẫn ở phụ lục.

- Kubernetes, "Admission Control in Kubernetes", ValidatingAdmissionWebhook ("Matching webhooks are called in parallel"):
  <https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/#validatingadmissionwebhook>
- Kubernetes, "Admission Webhook Good Practices", độ trễ thấp:
  <https://kubernetes.io/docs/concepts/cluster-administration/admission-webhooks-good-practices/#design-admission-webhooks-low-latency>
- Kyverno v1.19.2, webhook riêng cho policy có `timeoutSeconds`:
  <https://github.com/kyverno/kyverno/blob/v1.19.2/pkg/controllers/webhook/validating.go>
- Kyverno release notes: <https://github.com/kyverno/kyverno/releases/tag/v1.19.2>,
  <https://github.com/kyverno/kyverno/releases/tag/v1.20.0>

## Thông tin thêm

Phụ lục: [`appendix/0090-image-policy-split.md`](appendix/0090-image-policy-split.md) (chẩn đoán trên k3d, phương pháp đo, số đo từng
phương án, số đo trên k3d sau khi tách, nguồn Kubernetes và Kyverno kèm dòng).
