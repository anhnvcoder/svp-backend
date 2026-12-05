# Dựng đường GitOps của stg trên k3d và so với buổi stg

Loại tài liệu (Diátaxis): **tutorial**, làm theo từng bước từ đầu tới cuối; lệnh tra cứu ở [`docs/reference/k8s.md`](../reference/k8s.md).

> **Tóm tắt**
>
> - **Dựng gì:** cluster k3d `svp` đóng vai stg. Argo CD kéo cấu hình từ `svp-gitops` và chart từ repo này trên GitHub, rồi dựng cùng
>   cây Application, cùng wave, cùng overlay `envs/stg/` như buổi stg trên EKS.
> - **Vì sao:** tập lại phần GitOps của buổi stg (cài Argo CD, chờ wave, phép kiểm) mà không tốn tiền, và nhìn tận nơi Kyverno, mesh,
>   External Secrets, Rollout chạy thật.
> - **Phí:** 0 USD; chỉ tốn máy. Số đo trên máy 16 GB (Docker VM 9,7 GiB, 8 CPU): từ lệnh `make k8s-gitops-up` tới 33 Application
>   Healthy 25m19s (gồm 4m33s kiểm image); `docker stats` khi cả 33 đã yên: node server 4,6 GiB, node agent 3,7 GiB. Từ bước 2
>   tới gỡ xong ở bước 10: 33 phút.

Luồng của trang, từ lệnh dựng tới lệnh gỡ; số wave là số thật của `argocd/apps/components.json` với component chạy trên k3d:

```mermaid
flowchart LR
    up["make k8s-gitops-up<br/>kiểm image, cluster mới,<br/>Secret nguồn, Argo CD"]
    root["svp-root<br/>chart argocd/root"]
    apps["svp-apps<br/>chart argocd/apps"]
    w0["wave 0<br/>cert-manager, envoy-gateway,<br/>external-secrets"]
    w1["wave 1<br/>svp-cluster, Istio"]
    w2["wave 2<br/>cloudnative-pg, kyverno,<br/>argo-rollouts, reloader"]
    w3["wave 3<br/>keda, svp-policy,<br/>observability nền"]
    w4["wave 4<br/>svp-data,<br/>blackbox-exporter"]
    w5["wave 5–6<br/>svp-observability,<br/>otel-collector"]
    w7["wave 7<br/>sáu service Go, web"]
    w8["wave 8<br/>opencost"]
    smoke["make k8s-smoke"]
    down["make k8s-down"]
    up --> root --> apps --> w0 --> w1 --> w2 --> w3 --> w4 --> w5 --> w7 --> w8 --> smoke --> down
```

Cluster đã dựng xong trông thế nào (namespace, luồng vào): sơ đồ `k3d-deployment` ở
[`explanation/deployment.md`](../explanation/deployment.md#kubernetes-cục-bộ-k3d).

## Trước khi bắt đầu

- Bạn đã làm xong [`first-run.md`](first-run.md) một lần: có `.env` (`make env`), Docker, `k3d`, `kubectl`, `helm`, `jq`
  theo mục "Cài đặt" của [`README.md`](../../README.md); `cosign` trên PATH nếu có, không thì script chạy image của nó.
- Bản clone [`svp-gitops`](https://github.com/anhnvcoder/svp-gitops) ở `../gitops`, cạnh repo này.
- Máy 16 GB: không stack compose `svp` nào chạy (script từ chối khi có), không cluster k3d nào khác chạy (kiểm ở bước 1; cluster
  tên khác thì `k3d cluster stop <tên>`: dừng, không xoá dữ liệu của nó).
- Mạng ra GitHub, GHCR và Sigstore: script kiểm chữ ký image trên máy, Argo CD kéo repo, node kéo image.

Mọi lệnh chạy ở gốc repo này. `kubectl` luôn ghi `--context k3d-svp`.

## 1. Kiểm điều kiện

```sh
k3d cluster list
make ps
```

Bạn sẽ thấy hai bảng rỗng: chỉ dòng tiêu đề `NAME   SERVERS   AGENTS   LOADBALANCER` của k3d và
`NAME      IMAGE     COMMAND   SERVICE   CREATED   STATUS    PORTS` của compose. Còn dòng nào thì gỡ nó trước (`make k8s-down` cho
cluster `svp`, `k3d cluster stop <tên>` cho cluster tên khác (chỉ dừng), `make down` cho compose).

Cập nhật ref của bản clone `svp-gitops`. Script đọc `origin/main` như lần fetch cuối, không tự fetch:

```sh
git -C ../gitops fetch origin
git -C ../gitops log -1 --format="%h %s" origin/main
```

Bạn sẽ thấy commit mà cluster sẽ dựng, ví dụ `eed94b8 chore(deps): update dependency anhnvcoder/svp-backend to v1.3.1 (#207)`.
`fetch` chỉ đổi ref remote; nhánh và working tree của bản clone giữ nguyên.

## 2. Dựng cluster bằng Argo CD

```sh
make k8s-gitops-up
```

`GITOPS_REV` mặc định là `main`. Lệnh làm theo thứ tự này, đỏ ở đâu thì dừng ở đó:

1. **Kiểm image trước khi tạo gì.** Mỗi file `envs/stg/images/*.yaml` ở commit đó: GHCR cho kéo ẩn danh, có chữ ký của nguồn phát hành,
   attestation `vuln` sạch CRITICAL và không quá 48 giờ, có provenance. Bạn sẽ thấy mỗi image một dòng

   ```text
   ok    ghcr.io/anhnvcoder/svp-backend/gateway@sha256:099e4e18… signed, one vuln attestation, both platforms, no CRITICAL, within 2880 minutes, provenance of 5691c9bd1148 …
   ok    release images at eed94b873739 of svp-gitops: GHCR serves every release image anonymously, each signed by its release source with a fresh, clean vuln attestation
   ```

2. **Cluster mới** 1 server + 1 agent, rồi namespace của dự án với Pod Security `restricted`.
3. **Secret nguồn** từ `.env` vào namespace `svp-secrets`; Argo CD chưa có nên ExternalSecret chưa có, script ghi `skip`.
4. **Argo CD**, AppProject `svp`, rồi root `svp-root` ở đúng commit đã kiểm.
5. **Chờ** mọi Application `Synced`, `Healthy`, sync cuối `Succeeded`; giữa chừng ghi DSN của GlitchTip vào Secret khi GlitchTip chạy.

Bạn sẽ thấy (rút gọn):

```text
ok    cluster svp created
ok    nodes run arm64: the root Application gets nodeArch=arm64
ok    the project's namespaces (svp svp-data svp-obs svp-edge svp-mesh svp-secrets) enforce Pod Security restricted
ok    source Secrets of svp-secrets applied from .env: pg-superuser, pg-roles, s3-root, …, web, obs
skip  ExternalSecrets of the server: none yet; Argo CD creates them (chart svp-cluster), each built from its source then
helm upgrade --install argocd (argo-cd 10.11.7, namespace argocd, values base/argo-cd.yaml)
ok    Argo CD installed
ok    Application svp-root reads eed94b873739 of https://github.com/anhnvcoder/svp-gitops.git (HTTPS, no credentials), charts of 5691c9bd1148, nodeArch arm64, env stg, platform k3d
wait  0/33 Applications ready; svp-root(-/-/-) and 32 not created yet
…
wait  20/33 Applications ready; … svp-data(Synced/Healthy/Running) and 10 not created yet
…
ok    33 Applications Synced and Healthy, their syncs Succeeded, at eed94b873739 of svp-gitops
ok    Application svp-root follows refs/heads/main of svp-gitops, still at eed94b873739: nothing new to roll out
ok    CA written to .k8s/ca.crt
```

Dòng `follows refs/heads/main` chuyển root từ commit sang nhánh. `svp-apps` vì thế sync lại mọi Application một lượt theo wave, nên vài
phút sau lệnh xong `svp-root` còn `Progressing`; không có gì để làm, chờ nó về `Healthy`.

**Trong lúc chờ**, mở terminal thứ hai, sau dòng `ok    Argo CD installed` (trước đó CRD `Application` chưa có, lệnh báo `the server
doesn't have a resource type "applications"`):

```sh
kubectl --context k3d-svp -n argocd get applications.argoproj.io -w
```

Bạn sẽ thấy Application hiện theo từng đợt, mỗi đợt một wave, đợt sau chỉ tới khi mọi Application của đợt trước `Healthy`. Mốc đo
được, tính từ lúc root được tạo (1m52s sau khi node của cluster chạy):

| Wave | Application | Xuất hiện sau root | Wave kéo dài |
| --- | --- | --- | --- |
| 0 | `cert-manager`, `envoy-gateway`, `external-secrets` | 0m07s | 0m48s |
| 1 | `svp-cluster`, `istio-base`, `istiod`, `istio-cni`, `ztunnel` | 0m55s | 0m44s |
| 2 | `cloudnative-pg`, `kyverno`, `argo-rollouts`, `reloader` | 1m39s | 4m01s |
| 3 | `keda`, `kube-prometheus-stack`, `svp-policy`, `plugin-barman-cloud`, `loki`, `tempo`, `pyroscope` | 5m40s | 2m46s |
| 4 | `svp-data`, `blackbox-exporter` | 8m26s | 3m47s |
| 5 | `svp-observability` | 12m13s | 1m41s |
| 6 | `otel-collector` | 13m54s | 0m27s |
| 7 | `gateway`, `user-service`, `video-service`, `engagement-service`, `feed-service`, `media-worker`, `web` | 14m21s | 3m36s |
| 8 | `opencost` | 17m57s | 0m53s |

Mọi Application Healthy 18m50s sau root. Dừng watch bằng `Ctrl-C`.

## 3. Xem cây Application trong Argo CD

```sh
make k8s-ui-argocd
```

Bạn sẽ thấy lệnh in cách lấy mật khẩu rồi giữ port-forward:

```text
password of admin: kubectl --context k3d-svp -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
kubectl --context k3d-svp -n argocd port-forward --address 127.0.0.1 service/argocd-server 8081:443
Forwarding from 127.0.0.1:8081 -> 8080
```

Ở terminal khác, in mật khẩu `admin` (16 ký tự; đừng dán vào đâu):

```sh
kubectl --context k3d-svp -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

Mở `https://127.0.0.1:8081` (chứng chỉ tự ký của Argo CD, trình duyệt cảnh báo một lần), đăng nhập `admin`.
Ba chỗ nên xem trong UI; mỗi gạch dẫn tài liệu Argo CD về hành vi đó, còn lệnh `kubectl` sau danh sách cho cùng dữ liệu
từ terminal:

- Mở `svp-root`: cây app-of-apps hai tầng. `svp-root` (chart `argocd/root`) sinh đúng một Application `svp-apps` (chart `argocd/apps`),
  `svp-apps` sinh một Application cho mỗi component. Mẫu này:
  [App Of Apps Pattern](https://argo-cd.readthedocs.io/en/stable/operator-manual/cluster-bootstrapping/#app-of-apps-pattern-alternative).
- Ở danh sách Application, lọc **Health** để thấy cái nào còn `Progressing`. Các trạng thái và cách Argo CD tính chúng:
  [Resource Health](https://argo-cd.readthedocs.io/en/stable/operator-manual/health/).
- Mở một Application con, phần **Details**: annotation `argocd.argoproj.io/sync-wave` là wave của nó.
  Wave quyết định thứ tự sync: [Sync Phases and Waves](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/).

Cùng thông tin đó từ terminal, xếp theo wave (cột `WAVE` là annotation trên, cột `HEALTH` là trạng thái mà bộ lọc
Health dùng):

```sh
kubectl --context k3d-svp -n argocd get applications.argoproj.io --sort-by='.metadata.annotations.argocd\.argoproj\.io/sync-wave' -o custom-columns='WAVE:.metadata.annotations.argocd\.argoproj\.io/sync-wave,NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,NAMESPACE:.spec.destination.namespace'
```

Bạn sẽ thấy (rút gọn) hai root không có wave, rồi 31 component theo wave:

```text
WAVE     NAME                    SYNC        HEALTH        NAMESPACE
<none>   svp-apps                OutOfSync   Progressing   argocd
<none>   svp-root                Synced      Progressing   argocd
0        envoy-gateway           Synced      Healthy       envoy-gateway-system
1        svp-cluster             Synced      Healthy       cert-manager
2        kyverno                 Synced      Healthy       kyverno
4        svp-data                Synced      Healthy       svp-data
7        gateway                 Synced      Healthy       svp
8        opencost                Synced      Healthy       svp-obs
```

Hai root `Progressing` là lượt sync lại sau khi chuyển sang nhánh (bước 2). Dừng port-forward bằng `Ctrl-C` khi xong bước này.

## 4. Đối chiếu wave với `components.json`

Danh sách component, wave và nền tảng nằm ở `argocd/apps/components.json` của `svp-gitops`:

```sh
git -C ../gitops show origin/main:argocd/apps/components.json | jq -r '.components[] | [.wave, .name, (.platforms // ["all"] | join(",")), (if .gitopsOnly then "gitopsOnly" else "" end)] | @tsv' | sort -n
```

Bạn sẽ thấy (rút gọn) cột wave, tên, nền tảng (`all` khi trường `platforms` vắng) và cờ `gitopsOnly`:

```text
-1  karpenter                     eks
0   cert-manager                  all
0   external-secrets              all  gitopsOnly
1   aws-load-balancer-controller  eks
1   svp-cluster                   all
2   cloudnative-pg                k3d
3   ack-prometheusservice         eks
3   grafana-operator              eks
3   loki                          k3d
4   blackbox-exporter             k3d
4   blackbox-exporter-public      eks
4   svp-data                      all
7   gateway                       all
8   opencost                      all
```

Đối chiếu với bảng của bước 3:

- Component `eks` (`karpenter`, `aws-load-balancer-controller`, `ack-prometheusservice`, `grafana-operator`,
  `blackbox-exporter-public`) không có Application trên k3d. Chúng gọi API AWS: node EC2, target group, AMP, Managed Grafana, probe
  domain công khai.
- Component `k3d` (`cloudnative-pg`, `plugin-barman-cloud`, `loki`, `tempo`) thay dịch vụ managed: RDS, CloudWatch Logs, X-Ray;
  `blackbox-exporter` (probe trong cluster) ứng với `blackbox-exporter-public` của EKS (cùng chart, probe domain công khai).
- `external-secrets` có `gitopsOnly`: chỉ đường này cài; đường dev `make k8s-up` không có nó.

31 component chạy trên k3d cộng `svp-root` và `svp-apps` là 33 Application của dòng `ok    33 Applications …`.

## 5. Theo một giá trị từ overlay tới cluster

Chart nằm ở `deploy/helm/*` của repo này, tại commit `revision` của `envs/stg/charts.yaml` (bước 2 in `charts of 5691c9bd1148`).
Values chồng theo thứ tự: `base/` của `svp-gitops`, rồi `platforms/k3d/` khi component có file ở đó, rồi overlay `envs/stg/`. Theo
`SENTRY_ENVIRONMENT` của gateway. Overlay stg chỉ đổi đúng một giá trị:

```sh
git -C ../gitops show origin/main:envs/stg/gateway.yaml
git -C ../gitops show origin/main:base/services/gateway.yaml | grep SENTRY_ENVIRONMENT
```

Bạn sẽ thấy overlay ghi `SENTRY_ENVIRONMENT: stg`, base ghi `SENTRY_ENVIRONMENT: k3d`.

Application `gateway` mang cả hai: file base là `valueFiles` (đọc từ git), overlay và image của `envs/stg/` là `valuesObject`
(nội dung chép vào Application):

```sh
kubectl --context k3d-svp -n argocd get applications.argoproj.io gateway -o jsonpath='{.spec.sources[0].helm.valueFiles}{"\n"}{.spec.sources[0].helm.valuesObject.env}{"\n"}{.spec.sources[0].helm.valuesObject.image}{"\n"}'
```

Bạn sẽ thấy:

```text
["$values/base/services/gateway.yaml"]
{"SENTRY_ENVIRONMENT":"stg"}
{"digest":"sha256:099e4e187038ffa29e202b96d83003979f4e65f6234e5b51902651450cb3ae7b","repository":"ghcr.io/anhnvcoder/svp-backend/gateway","tag":"5691c9bd1148"}
```

Giá trị thắng nằm trong Rollout và pod:

```sh
kubectl --context k3d-svp -n svp get rollouts.argoproj.io gateway -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="SENTRY_ENVIRONMENT")].value}{"\n"}'
kubectl --context k3d-svp -n svp get pods -l app.kubernetes.io/name=gateway -o jsonpath='{.items[0].spec.containers[0].image}{"\n"}'
```

Bạn sẽ thấy `stg`, rồi `ghcr.io/anhnvcoder/svp-backend/gateway:5691c9bd1148@sha256:099e4e18…`: đúng digest của
`envs/stg/images/gateway.yaml`, digest mà bước 2 đã kiểm chữ ký.

Lớp `platforms/k3d/` chỉ có `svp-cluster.yaml` (ExternalSecret đọc store `kubernetes`):

```sh
kubectl --context k3d-svp -n argocd get applications.argoproj.io svp-cluster -o jsonpath='{.spec.sources[0].helm.valueFiles}{"\n"}'
```

Bạn sẽ thấy `["$values/platforms/k3d/svp-cluster.yaml"]`. Trên EKS cùng Application đọc `platforms/eks/svp-cluster.yaml`; `envs/stg/`
giữ nguyên.

## 6. Kyverno chặn image lạ

Chart `svp-policy` (wave 3) cài ba policy cho namespace `svp`, mỗi policy kiểm một phần và có webhook riêng:

```sh
kubectl --context k3d-svp get imagevalidatingpolicies,mutatingpolicies,validatingpolicies,clusterpolicies
```

Bạn sẽ thấy ba dòng `imagevalidatingpolicy.policies.kyverno.io/…` `true` (kèm cảnh báo `ClusterPolicy is deprecated` của API cũ mà
lệnh liệt kê): `svp-images-sig` (prefix, digest, chữ ký), `svp-images-vuln` (attestation `vuln`) và `svp-images-prov` (provenance, vì
overlay stg bật `requireProvenance`). Policy ở chế độ Enforce nên vi phạm bị từ chối ngay, không ghi `PolicyReport`:

```sh
kubectl --context k3d-svp -n svp get policyreports
```

Bạn sẽ thấy `No resources found in svp namespace.`. Thử tạo một pod đúng Pod Security `restricted` nhưng image không phải bản phát
hành. `--dry-run=server` chạy qua admission rồi bỏ, không tạo gì:

```sh
kubectl --context k3d-svp -n svp run kyverno-probe --dry-run=server --image=docker.io/library/busybox:1.37 --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":65534,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"kyverno-probe","image":"docker.io/library/busybox:1.37","securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
```

Bạn sẽ thấy lệnh exit 1 với:

```text
Error from server: admission webhook "ivpol.validate.kyverno.svc-fail-finegrained-svp-images-sig" denied the request: Policy svp-images-sig failed: image not allowed in namespace svp, which runs only <name>@sha256:<digest> of a release source, <name> one of ghcr.io/anhnvcoder/svp-backend/{gateway, user-service, …}; ghcr.io/anhnvcoder/svp-frontend/{web}: docker.io/library/busybox:1.37
```

Busybox nằm ngoài mọi nguồn phát hành nên chỉ `svp-images-sig` từ chối. Image vi phạm nhiều policy thì message là của policy từ chối
trước, vì API server gọi ba webhook song song. Mỗi webhook có `failurePolicy: Fail`, hạn 30 s: Kyverno không trả lời kịp thì pod mới của
`svp` bị từ chối. Pod đầu của một image (và mọi image sau khi Kyverno restart) chờ một lần xác minh chưa có cache, khoảng 11–18 s trên
máy lab tới GHCR; các lần sau trúng cache, dưới 2 s. Lý do và số đo: [ADR-0090](../adr/0090-image-policy-split.md).
Policy và nguồn phát hành: [`reference/k8s.md`](../reference/k8s.md#kyverno-và-nguồn-phát-hành).

## 7. Mesh: Istio ambient

```sh
kubectl --context k3d-svp -n istio-system get pods -o wide
kubectl --context k3d-svp -n svp-mesh get pods
```

Bạn sẽ thấy `istiod` một pod, `istio-cni-node` và `ztunnel` mỗi node một pod (DaemonSet trên `k3d-svp-server-0`, `k3d-svp-agent-0`),
và một pod `waypoint-…` ở `svp-mesh`, tất cả `Running`.

Pod của `svp` được `istio-cni` chuyển lưu lượng qua ztunnel; dấu vết là annotation trên pod:

```sh
kubectl --context k3d-svp -n svp get pods -l app.kubernetes.io/name=feed-service -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.annotations.ambient\.istio\.io/redirection}{"\n"}{end}'
kubectl --context k3d-svp -n svp get peerauthentications.security.istio.io
```

Bạn sẽ thấy hai pod `feed-service-…` với `enabled` (pod Job `feed-service-migrate-…` đã xong thì để trống), rồi mỗi service một
`PeerAuthentication` mode `STRICT`: chỉ nhận kết nối mTLS từ trong mesh. Vì sao mesh, đường một request:
[mesh](../explanation/deployment.md#mesh-istio-ambient).

## 8. Data và Secret

```sh
kubectl --context k3d-svp -n svp-data get clusters.postgresql.cnpg.io
kubectl --context k3d-svp -n svp-data get pods
```

Bạn sẽ thấy Cluster `svp-pg` `Cluster in healthy state`, primary `svp-pg-1`; pod `kafka-0`, `s3-0`, `valkey-…`, `svp-ops-…`,
`svp-pg-1` `Running` và ba Job init `kafka-init-…`, `pg-bootstrap-…`, `s3-init-…` `Completed`.

Secret của dữ liệu không do script ghi thẳng: External Secrets Operator dựng chúng từ nguồn ở `svp-secrets`:

```sh
kubectl --context k3d-svp -n svp-data get externalsecrets.external-secrets.io
kubectl --context k3d-svp -n svp-secrets get secrets
```

Bạn sẽ thấy mỗi ExternalSecret của `svp-data` (`pg-roles`, `pg-tls`, `valkey-acl`…) với store `svp-store`, `SecretSynced`, `True`; ở
`svp-secrets` các Secret nguồn `Opaque` mà bước 2 ghi từ `.env` (`pg-roles`, `s3-users`, `valkey-users`, `web`, `obs`…). Lệnh chỉ in
tên và số key, không in giá trị. Trên EKS cùng ExternalSecret đọc AWS Secrets Manager.

## 9. Service và smoke

```sh
kubectl --context k3d-svp -n svp get rollouts.argoproj.io
kubectl --context k3d-svp -n svp get pods
```

Bạn sẽ thấy hai Rollout `gateway`, `web` với `DESIRED 2`, `AVAILABLE 2` (Argo Rollouts, canary qua HTTPRoute); các service khác là
Deployment. Pod `Running` của sáu service Go và web, cùng bốn Job `…-migrate-…` `Completed`.

```sh
make k8s-smoke
```

Script chạy luồng đầu-cuối qua `https://api.svp.localhost:8443`, tin CA ở `.k8s/ca.crt`. Bạn sẽ thấy mỗi bước một dòng `ok`, trong đó
`ok    video READY after 40 s, playlist_url and thumbnail_url set`, và dòng cuối `smoke: all steps passed` (đo: 1m43s).

## 10. Gỡ

```sh
make k8s-down
k3d cluster list
```

Bạn sẽ thấy k3d xoá cluster, network `k3d-svp` và volume của nó, dòng `Successfully deleted cluster svp!`; registry `k3d-svp-registry`
đi cùng cluster. `k3d cluster list` chỉ còn dòng tiêu đề. Volume compose và Postgres native không bị đụng.

## Bước trên stg ↔ trên k3d

Mỗi dòng một pha của buổi stg ([chương Buổi
stg](https://github.com/anhnvcoder/svp-infra/blob/main/docs/handbook/16-stg-session.md#kịch-bản-thực-tế) của `svp-infra`).

| Pha của buổi stg | Trên k3d | Vì sao khác |
| --- | --- | --- |
| 1. `Chuẩn bị` | Bước 1: `.env`, bản clone `svp-gitops`, không compose, không cluster khác | Cùng ý: điều kiện trước khi dựng |
| 2. `Kiểm account và DNS` | Không có | Không account; `*.svp.localhost` phân giải về loopback |
| 3. `Mở tính năng của buổi` | Không có | Không dịch vụ trả phí bật theo cờ; Grafana chạy trong cluster |
| 4. `Dựng env` | Đoạn đầu bước 2: `k3d` tạo cluster | Không VPC, EKS, RDS, MSK, ElastiCache; dữ liệu là `svp-data` trong cluster (wave 4) |
| 5. `Tunnel, secret, cache image` | Đoạn giữa bước 2: Secret nguồn `svp-secrets` từ `.env` | API ở `127.0.0.1:6550`, không tunnel; node kéo GHCR theo digest, không cache ECR |
| 6. `Cài Argo CD` | Đoạn giữa bước 2: `helm upgrade --install argocd`, AppProject, `svp-root` | Script thay root Terraform `aws/gitops/stg` và ApplicationSet `svp-bootstrap` |
| 7. `Chờ Argo CD` | Cuối bước 2: vòng `wait N/33`, GlitchTip init tự chạy | Không Karpenter dựng node, không target group của ALB |
| 8. `Phép kiểm lõi` | Bước 3–9, `make k8s-smoke` | Smoke vào Envoy trên loopback; không CloudFront, alarm email, bảo vệ account |
| 9. `Gỡ trong cluster và root gitops` | Không có | Cluster k3d không tạo gì ngoài nó, không có gì phải gỡ trước |
| 10. `Gỡ env` | Bước 10: `make k8s-down` | Một lệnh xoá cả cluster và registry |
| 11. `Đóng tính năng và quét sót` | `k3d cluster list` không còn `svp` | Không gì tính tiền, không account để quét |

## Chỉ AWS mới có

Cùng `envs/stg/`, cùng chart, cùng cây Application; phần dưới chỉ lộ khi chạy trên AWS. Giải thích đủ ở
[`explanation/deployment.md`](../explanation/deployment.md#aws) (bảng Local ↔ AWS) và chương [Buổi
stg](https://github.com/anhnvcoder/svp-infra/blob/main/docs/handbook/16-stg-session.md); trang này không giảng lại.

- **IAM và EKS Pod Identity:** pod gọi API AWS (S3, Secrets Manager…) bằng credential tạm của role gắn với ServiceAccount, không khoá
  nào nằm trong cluster. k3d dùng user và mật khẩu sinh vào `.env`.
- **Dịch vụ managed:** RDS for PostgreSQL, Amazon MSK, ElastiCache for Valkey, AMP, Amazon Managed Grafana, AWS Elemental MediaConvert
  thay `svp-pg`, `kafka`, `valkey`, Prometheus, Grafana, ffmpeg trong cluster. Component chỉ `eks` của bước 4 là phần nối cluster
  với chúng.
- **Mạng:** VPC nhiều tầng subnet, NAT, endpoint interface, API EKS private chỉ tới được qua tunnel SSM tới bastion.
- **Edge:** CloudFront, WAF, cert ACM, ALB internal trước Envoy ([`edge.md`](../explanation/edge.md)).
- **Karpenter và startup taint:** node workload sinh theo pod đang chờ, mang taint `cni.istio.io/not-ready` tới khi Istio sẵn sàng.
  k3d có node trước mesh nên không cần ([Karpenter](../explanation/deployment.md#karpenter-node-theo-pod-đang-chờ)).
- **Chi phí:** buổi stg tính tiền theo giờ từ lúc dựng env tới lúc gỡ xong; số đo ở mục [Chi
  phí](https://github.com/anhnvcoder/svp-infra/blob/main/docs/handbook/16-stg-session.md#chi-phí) của chương.

Lỗi chỉ EKS mới gặp (deadlock wave và taint Istio, tunnel SSM rớt, KMS của AMP) không tái hiện được ở đây: đọc [Kiểm tra và vận
hành](https://github.com/anhnvcoder/svp-infra/blob/main/docs/handbook/16-stg-session.md#kiểm-tra-và-vận-hành) của chương.

## Đọc gì tiếp

- [`docs/reference/k8s.md`](../reference/k8s.md): mọi lệnh của cluster, `GITOPS_REV`, `make k8s-secrets` trên cluster GitOps, diễn tập
  `make drill-k8s-gitops`.
- [`explanation/delivery.md`](../explanation/delivery.md#hai-repo-code-và-cấu-hình-triển-khai): vì sao cấu hình ở repo `svp-gitops`, image
  đi từ CI tới `envs/stg/images/` thế nào.
- [README của `svp-gitops`](https://github.com/anhnvcoder/svp-gitops#root-hai-tầng-và-bootstrap): root hai tầng, lớp nền tảng.
