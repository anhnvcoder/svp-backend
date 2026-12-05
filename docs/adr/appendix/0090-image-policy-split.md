# Phụ lục ADR-0090: Tách policy image thành ba ImageValidatingPolicy `-sig`, `-vuln`, `-prov`, webhook riêng gọi song song, Kyverno v1.19.2

Phụ lục của [ADR-0090](../0090-image-policy-split.md): chẩn đoán, phương pháp đo, số đo của từng phương án, số đo trên k3d sau khi tách
và nguồn Kubernetes, Kyverno kèm dòng. Đây là lịch sử, nên giữ ngày và giờ UTC của lúc đo. Mọi phép đo chạy từ cùng một máy lab (Docker VM
8 vCPU, cắm sạc, Low Power Mode tắt; GHCR trả header `X-Github-Edge-Region: southeastasia`), đọc GHCR và TUF ẩn danh.

## Thuật ngữ đo

- **Policy stg**: `helm template svp-policy deploy/helm/svp-policy --set imageVerification.requireProvenance=true` ở `main` trước khi
  tách (như overlay `envs/stg/svp-policy.yaml` của `svp-gitops`; `releaseRegistry` mặc định GHCR, như k3d).
- **Ảnh đo**: digest của `media-worker`, `user-service` (nguồn `backend`, tag `4cc5996926a2`) và `web` (nguồn `web`, tag `c93fac516543`)
  ở `envs/stg/images/` của `svp-gitops` `7fd8b57`. Mỗi digest có đúng ba Sigstore bundle referrer: chữ ký, `vuln`, provenance.
- **Lạnh CLI**: wall clock của một `docker run --rm` mới chạy `kyverno apply <policy> --resource <Pod của một Ảnh đo>`; tiến trình mới
  không có cache nào, kể cả TUF. Trung vị của ba lần. `kyverno apply` gọi cùng engine (`HandleValidating`) mà handler webhook dùng.
- **Lạnh song song**: ba `docker run --rm` mới khởi động cùng lúc, mỗi cái một trong ba policy tách với cùng Pod; wall clock từ lúc gọi cái
  đầu tới lúc cái cuối thoát, như API server chờ webhook chậm nhất. Trung vị của ba lần.
- **Probe**: `kubectl --context k3d-svp -n svp run kyverno-probe-<n> --dry-run=server --image=<Ảnh đo>` với securityContext đạt Pod
  Security `restricted` (như bước 6 của [tutorial k3d](../../tutorials/k3d-gitops.md#6-kyverno-chặn-image-lạ)); webhook có
  `sideEffects: NoneOnDryRun` nên dry run vẫn qua Kyverno. Lạnh: Probe đầu của một image sau khi pod admission controller mới Ready; ấm:
  lần lặp cùng image.

## Chẩn đoán trên k3d (Kyverno v1.19.1, một policy), 2026-12-04 17:54–19:13Z

Cluster GitOps k3d `svp`, admission controller một replica, request CPU 100m, không limit CPU.

| Phép | Probe lạnh | API server | Kyverno ghi review | CPU-giây của container `kyverno` |
| --- | --- | --- | --- | --- |
| Rảnh, ba lần `media-worker` (18:54, 18:57, 19:00Z) | exit 1, `context deadline exceeded` | cắt ở 30,0 s | 44,6 / 45,9 / 44,7 s | 1,03 / 1,08 / 0,80 |
| Rảnh, `user-service` (19:11Z) | exit 1 | cắt ở 30,0 s | 39,9 s | 0,83 |
| Node bận (docker stats 716 %), `video-service` (19:07Z) | exit 1 | cắt ở 30,0 s | 46,1 s | — |

- Ấm lúc rảnh 2,5–2,8 s; ấm khi tổng docker stats hai node 593–865 % chỉ 2,9–3,5 s. Với mọi Probe ấm, API server trừ Kyverno 0,003–0,13 s:
  thời gian không nằm trước Kyverno. CoreDNS trả lời 0–52 ms; mỗi lời gọi TUF, GHCR từ máy 0,27–0,81 s.
- Log `verifier.go` của Kyverno cho một Probe lạnh (18:57:36Z): ba lần xác minh xong lúc 18:57:41, 18:57:58, 18:58:10Z, mỗi lần 12–17 s,
  nối tiếp; Kyverno xong ~44 s, sau khi API server đã bỏ cuộc ở 30 s.
- Khoá cache theo chuỗi image: `media-worker@<digest>` lạnh 42,0 s khi `media-worker:<tag>@<digest>` của pod KEDA đã được xác minh trong
  cùng pod. Restart pod mất cache: admission controller mới lúc 19:06:52Z, KEDA nâng `media-worker` lúc 19:08:16Z, ReplicaSet
  `FailedCreate … context deadline exceeded` lúc 19:08:46Z, đúng sự cố ban đầu. Kyverno cũng tự thoát khi API server của k3s nghẽn.
- Lúc dựng cluster (tới 18:25:50Z) API server từ chối 13 CREATE của Pod sau đúng 30,0 s mỗi lần, nhận 14 CREATE trung bình 10,1 s.

## Phương án, đo ngoài cluster, 2026-12-05

### Một policy theo phiên bản (K) và bỏ phép chữ ký (S), 00:49–01:15Z

| Phép | Phiên bản | Policy | media-worker s (ba lần; trung vị) | user-service s | web s |
| --- | --- | --- | --- | --- | --- |
| Hiện trạng | v1.19.1 | stg | 42,92 / 44,52 / 44,38; **44,38** | 43,78 / 41,90 / 41,93; **41,93** | 43,61 / 42,33 / 44,50; **43,61** |
| K | v1.19.2 | stg | 26,10 / 27,99 / 27,44; **27,44** | 25,88 / 27,71 / 25,83; **25,88** | 26,43 / 27,20 / 27,35; **27,20** |
| K | v1.20.0 | stg | 25,98 / 27,72 / 27,67; **27,67** | 27,59 / 26,91 / 27,70; **27,59** | 26,39 / 34,11 / 26,12; **26,39** |
| S | v1.19.2 | stg bỏ phép chữ ký | 21,04 / 20,47 / 19,53; **20,47** | 21,29 / 18,61 / 19,52; **19,52** | 19,60 / 20,13 / 19,61; **19,61** |
| S | v1.20.0 | stg bỏ phép chữ ký | 19,98 / 22,10 / 19,38; **19,98** | 19,89 / 21,02 / 19,61; **19,89** | 20,62 / 19,61 / 20,29; **20,29** |

- CLI v1.19.1 lạnh 41,9–44,5 s, khoảng của admission controller ở chẩn đoán (39,9–46,1 s): Lạnh CLI dùng được làm thước đo. Khởi động
  container 0,30–0,45 s.
- Theo host (cosign v3.1.3, `media-worker`, mỗi lệnh một lần): `verify` 9,64 s, `verify-attestation --type vuln` 9,67 s, `--type
  slsaprovenance1` 14,21 s. Mỗi lệnh đọc mọi bundle hai lượt nối tiếp: GET `referrers/` (404), GET tag dự phòng `sha256-<hex>`, rồi mỗi
  bundle một GET manifest, một GET blob trên GHCR (307) và một GET trên CDN blob; 18 request GHCR mỗi lệnh, mỗi request 0,28–0,43 s, mỗi
  lượt ~3,2 s. TUF lạnh ~2,6–2,8 s mỗi tiến trình.
- Suy ra, không đo trong Kyverno: v1.19.1 tương ứng ~12–13 lượt đọc bundle, v1.19.2 ~7–8, S ~5–6. Thời gian tỉ lệ với số lượt đọc nối
  tiếp nhân độ trễ GHCR.
- L không đo được: stg không còn digest nào ở định dạng cũ. Spike `bundle-spike` của `svp-labs`: 14–16 s với v1.19.1 trên bản phát hành
  định dạng cũ.

### Ba policy tách (P), 01:20–01:39Z

Ba file tách dựng từ Policy stg theo đúng quy tắc của mục 1 ADR; mỗi `validations` của Policy stg có đúng một lần, ở đúng một file; phần
spec trước `attestations` giống Policy stg từng dòng. CLI hai phiên bản nhận cả ba, kể cả `required: true` của `validationConfigurations`
với `-vuln`, `-prov` (không gọi `verifyImageSignatures`).

| Phiên bản | Ảnh đo | Lạnh song song s (ba lần) | Trung vị s | Từng policy s, lần 1 (sig / vuln / prov) |
| --- | --- | --- | --- | --- |
| v1.19.2 | media-worker | 14,33 / 13,92 / 13,35 | **13,92** | 14,32 / 13,83 / 13,06 |
| v1.19.2 | user-service | 15,84 / 13,36 / 13,51 | **13,51** | 14,59 / 15,83 / 15,46 |
| v1.19.2 | web | 14,07 / 14,31 / 13,40 | **14,07** | 14,05 / 14,02 / 13,40 |
| v1.20.0 | media-worker | 13,47 / 13,85 / 13,64 | **13,64** | 13,46 / 13,01 / 12,74 |
| v1.20.0 | user-service | 13,83 / 14,04 / 13,92 | **13,92** | 12,99 / 12,93 / 13,81 |
| v1.20.0 | web | 14,17 / 14,12 / 13,74 | **14,12** | 14,15 / 13,37 / 13,28 |

- Không policy nào chậm hẳn: mỗi policy tách ~13–14 s, nên bộ ba ≈ một nửa K chứ không một phần ba. Suy ra: một tiến trình có phần cố định
  ~6–7 s (khởi động, TUF, lượt đọc bundle chung) cộng ~7 s mỗi phép xác minh nối tiếp.
- Đối chứng cùng buổi: K một vòng 26,0–27,8 s, khớp buổi trước, nên P nhanh hơn nhờ tách, không nhờ mạng.
- Ba policy trong một tiến trình: v1.19.2 26,6–27,2 s (đánh giá nối tiếp, ≈ K); v1.20.0 15,4–15,9 s (đánh giá song song). Trên v1.19.2
  lợi ích của P đến hoàn toàn từ webhook riêng mà API server gọi song song.
- Luật chọn: phương án đầu tiên theo thứ tự K (v1.19.2 trước v1.20.0), P, S, L có trung vị ≤ 20 s ở mọi Ảnh đo. K không đạt, P v1.19.2 đạt.

## Xác nhận trên k3d sau khi tách, 2026-12-05 02:55–03:38Z

Cluster k3d `svp` của đường dev (`make k8s-up`, working tree), Kyverno v1.19.2 (ba image đang chạy khớp digest của `base/kyverno.yaml`).
Release `svp-policy` nâng bằng `--set imageVerification.mode=Enforce --set imageVerification.requireProvenance=true`: ba policy
`svp-images-sig`, `-vuln`, `-prov` Deny, Fail, 30 s, READY; ba webhook
`ivpol.validate.kyverno.svc-fail-finegrained-svp-images-{sig,vuln,prov}`, Fail, 30 s, `NoneOnDryRun`. Mỗi vòng: `rollout restart`
admission controller, chờ ba policy sẵn sàng, rồi mỗi Ảnh đo một Probe lạnh và
một Probe ấm. Cột webhook là hiệu `_sum` của `apiserver_admission_webhook_admission_duration_seconds` theo từng webhook.

| Vòng | Ảnh đo | Giờ lạnh UTC | Wall lạnh s | Webhook lạnh s (sig / vuln / prov) | Wall ấm s |
| --- | --- | --- | --- | --- | --- |
| 1 | media-worker | 03:31:16 | 15,919 | 13,469 / 14,216 / 15,662 | 1,681 |
| 1 | user-service | 03:31:36 | 11,390 | 8,997 / 9,726 / 11,186 | 1,652 |
| 1 | web | 03:31:50 | 11,239 | 11,175 / 9,798 / 9,088 | 1,673 |
| 2 | media-worker | 03:32:34 | 15,265 | 15,074 / 13,746 / 12,477 | 1,831 |
| 2 | user-service | 03:32:54 | 10,636 | 7,820 / 9,143 / 10,554 | 1,643 |
| 2 | web | 03:33:08 | 10,752 | 8,009 / 9,439 / 10,684 | 1,798 |
| 3 | media-worker | 03:33:54 | 17,665 | 16,616 / 14,825 / 17,595 | 1,840 |
| 3 | user-service | 03:34:15 | 11,020 | 8,002 / 9,520 / 10,946 | 1,677 |
| 3 | web | 03:34:30 | 10,858 | 10,795 / 8,113 / 9,374 | 1,801 |

- Trung vị lạnh: `media-worker` 15,92 s, `user-service` 11,02 s, `web` 10,86 s; 18/18 Probe exit 0. Wall lớn hơn webhook chậm nhất
  0,06–0,26 s: ba webhook chạy song song. Ba lời gọi cùng lúc vào một pod (request CPU 100m) không chậm hơn CLI.
- Probe lạnh đầu sau mỗi restart luôn là `media-worker` (thứ tự cố định) và chậm hơn hai image sau 4,5–6,8 s, nhiều khả năng do lượt khởi
  tạo của pod mới (TUF, client); suy ra từ thứ tự, không trace. 15–18 s vì vậy là số của image đầu tiên sau restart, trường hợp xấu nhất
  của sự cố gốc.
- `admission-metrics.sh` sau ba vòng: API server 54 lời gọi webhook `ivpol.*` (18 Probe × 3), trung bình 6,49 s, 0 lời gọi > 25 s; Kyverno
  mỗi policy 6 lần của vòng cuối (metric mất khi pod restart), 0 lần > 20 s.
- Event `FailedCreate` ở `svp` từ 03:30:12Z: không Event timeout nào của ba webhook; sau drill có hai Event là lời từ chối mà ca (b) chờ.
- Drill chuỗi cung ứng (`make drill-k8s-supplychain SUPPLYCHAIN_ENFORCE_TMP=1`, release về Audit, đường dev không bật provenance nên hai
  policy), 03:34:58–03:37:38Z: 12/12 test Chainsaw qua. (a), (c), (f), (l), nửa nhận của (h) và chiều web→backend của (m) SKIP:
  đường dev không chạy image GHCR đã ký ((a), (f), (h)) và không bật provenance ((l)), (c) thiếu `SUPPLYCHAIN_VULNERABLE`; (b) bị `-sig`
  từ chối vì chữ ký, (i) bị `-vuln` từ chối vì thiếu attestation `vuln`, (d), (e) và nửa từ chối của (h) bị `-sig` từ chối vì prefix hay
  digest.

## Nguồn Kubernetes và Kyverno

Tài liệu Kubernetes đọc từ `kubernetes/website` ngày 2026-12-05; mã Kyverno ở tag v1.19.2 (commit `e63308f1`) và v1.20.0
(commit `f666af06`).

- **Webhook validating được gọi song song.** "Admission Control in Kubernetes", mục ValidatingAdmissionWebhook
  (<https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/#validatingadmissionwebhook>): "Matching webhooks are
  called in parallel; if any of them rejects the request, the request fails." Mutating thì "called in serial". "Admission Webhook Good
  Practices"
  (<https://kubernetes.io/docs/concepts/cluster-administration/admission-webhooks-good-practices/#design-admission-webhooks-low-latency>):
  "This is unlike validating webhooks, which get called in parallel." Hạn là của từng webhook, 1–30 s
  (<https://kubernetes.io/docs/reference/access-authn-authz/extensible-admission-controllers/#timeouts>).
- **Lời từ chối đến trước.** `staging/src/k8s.io/apiserver/pkg/admission/plugin/webhook/validating/dispatcher.go`
  (cùng file ở repo `kubernetes/apiserver`, tag v0.37.3:
  <https://github.com/kubernetes/apiserver/blob/v0.37.3/pkg/admission/plugin/webhook/validating/dispatcher.go#L126-L245>):
  mỗi webhook một goroutine (`wg.Add(len(relevantHooks))`, `go func`), `wg.Wait()` chờ tất cả, lỗi gom qua channel theo thứ tự đến, trả
  `errs[0]` ("just return the first one").
- **Webhook riêng cho policy có `timeoutSeconds`.** Kyverno `pkg/controllers/webhook/validating.go`, `buildWebhookRules`
  (<https://github.com/kyverno/kyverno/blob/v1.19.2/pkg/controllers/webhook/validating.go#L27-L40>, giống ở v1.20.0): policy vào nhóm
  fine-grained khi có `matchConditions`, `matchPolicy: Exact` hay `GetTimeoutSeconds() != nil`; `GetTimeoutSeconds` của
  ImageValidatingPolicy trả `spec.webhookConfiguration.timeoutSeconds` (module `kyverno/api`, `imagevalidating_policy.go` dòng
  104–110). Ở v1.20.0
  (<https://github.com/kyverno/kyverno/blob/v1.20.0/pkg/controllers/webhook/validating.go#L167-L177>, dòng 481–487): tên webhook
  `<name>-fail-finegrained-<policy>`, path `/ivpol/validate/<policy>`.
- **Handler chỉ đánh giá policy của path.** `pkg/webhooks/resource/ivpol/handler.go`
  (<https://github.com/kyverno/kyverno/blob/v1.19.2/pkg/webhooks/resource/ivpol/handler.go#L92-L96>;
  <https://github.com/kyverno/kyverno/blob/v1.20.0/pkg/webhooks/resource/ivpol/handler.go#L56-L98>): `policyNames` đọc tên từ path,
  `MatchNames(policyNames(ctx)...)`.
- **Cache.** v1.19.2 `pkg/image/verification/cache/client.go`
  (<https://github.com/kyverno/kyverno/blob/v1.19.2/pkg/image/verification/cache/client.go#L95-L97>): khoá là UID, `resourceVersion` của
  policy, rule và image, nên mỗi policy có mục riêng. v1.20.0 `pkg/image/verification/cache/interface.go`
  (<https://github.com/kyverno/kyverno/blob/v1.20.0/pkg/image/verification/cache/interface.go#L7-L11>): "Entries are keyed by what was
  verified, not by the policy that asked". Ba policy tách xác minh ba thứ khác nhau nên mục của chúng không trùng ở phiên bản nào.
- **Đánh giá nhiều policy trong một request.** `pkg/cel/policies/ivpol/engine/engine.go`: v1.19.2 lặp `for _, ivpol := range policies`
  (<https://github.com/kyverno/kyverno/blob/v1.19.2/pkg/cel/policies/ivpol/engine/engine.go#L542-L552>); v1.20.0 "Evaluate all
  already-compiled policies concurrently"
  (<https://github.com/kyverno/kyverno/blob/v1.20.0/pkg/cel/policies/ivpol/engine/engine.go#L657-L678>, PR
  <https://github.com/kyverno/kyverno/pull/17496>).
- **Phiên bản.** Chart `kyverno` 3.9.2 → appVersion v1.19.2, 3.10.0 → v1.20.0 (<https://kyverno.github.io/kyverno/index.yaml>). Release
  notes v1.19.2 không có dòng nào về đọc bundle một lần mỗi lượt (`loadBundles` mà 0040 mục 6 nêu); dòng gần nhất "bound the reads image
  verification makes from a registry" (<https://github.com/kyverno/kyverno/pull/17996>).
