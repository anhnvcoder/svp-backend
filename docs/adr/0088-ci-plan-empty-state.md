# 0088. Plan root env từ state rỗng trên CI

- Trạng thái: Chấp nhận
- Ngày: 2026-11-30
- Người quyết: người học (duyệt qua PR), AI đề xuất

## Bối cảnh và vấn đề

- Job `plan` của `svp-infra` ([0076](0076-terraform-plan-infracost-pr.md) §7) chỉ plan `aws/envs/<env>` khi state của nó có resource,
  tức khi buổi đang mở. Giữa các buổi root env không có lượt CI nào: lỗi lúc plan (data source đọc baseline, validation của biến,
  precondition, quyền đọc của role plan) chỉ lộ khi người học chạy plan đầu buổi.
- Phần riêng của prd (3 AZ, Multi-AZ, khoá chống xoá, cỡ `prd.tfvars`) chưa từng chạy plan với account thật. Buổi prd chạy một lần, tính
  phí theo giờ từ lúc apply đầu tiên; lỗi lúc plan lộ giữa buổi là giờ trả tiền dùng để sửa code, rồi chờ PR và CI.
- Test giả của `svp-infra` (`make test`, `make inventory-check`) chạy provider giả, không thấy data source thật của account hay quyền
  của role plan.

## Yếu tố quyết định

- Lỗi lúc plan của root env lộ trên PR, trước buổi, không tốn tiền.
- Không thêm quyền, secret, biến hay trigger cho job `plan`; giữ mọi bảo đảm của 0076 (không ghi hay khoá state, che giá trị, token mới
  mỗi lệnh, người học duyệt từng lượt).
- Không giá trị bí mật nào của buổi lên CI.
- Không đỏ giả: root không plan được vì tài nguyên chỉ có trong buổi thì bỏ qua có thông báo.

## Phương án đã cân nhắc

- Giữ như cũ (bỏ root env khi state rỗng): không việc gì; lỗi lúc plan của prd chỉ lộ trong buổi prd.
- **Plan dựng trên CI**: mỗi lượt plan giữa buổi chạy root env từ state rỗng với account thật; tóm tắt dài, khoá media phải sinh tạm.
- Plan tay của người học trước buổi (SSO, `aws/scripts/tf.sh`): không đổi CI, nhưng là một việc tay mỗi lần đổi `aws/`, không bản ghi
  trên PR, dễ quên; plan của người học đọc được cả dữ liệu mà role plan bị Deny.

## Kết quả quyết định

Chọn Plan dựng trên CI, vì lộ lỗi lúc plan trên đúng PR gây ra nó, bằng role và kiểm soát 0076 đã có.

### 1. Plan dựng

Khi `terraform state pull` của `aws/envs/<env>` không có resource, `ci/terraform-plan.sh plan <env>` vẫn plan root đó từ state rỗng
(mọi thay đổi là `create`), cùng `-var-file` như lượt buổi mở. `media_signing_public_keys` = `{a = <khoá công khai RSA 2048 sinh mới
trong lượt chạy>}`: biến bắt buộc ít nhất một khoá PEM, state rỗng không có khoá nào để lấy. Khoá riêng không rời lượt chạy: chỉ qua pipe
của `openssl`, không ghi đĩa, không vào log. Root `aws/accounts/<env>` vẫn plan với `session_open=false`.

Heading của mục root env trong tóm tắt đúng chữ
`No session open: a build from an empty state, with a throwaway media signing key.`, một dấu cách rồi tới số đếm, để người đọc
comment không nhầm lượt này với plan của buổi đang mở.

### 2. Ngoại lệ `managed_grafana` `session`

Cờ `managed_grafana` của env là `session` trong `aws/paid-features.json` thì không plan root env khi không có buổi: workspace Grafana mà
`data.aws_grafana_workspace` đọc chỉ có trong buổi. Tóm tắt và notice ghi
`aws/envs/<env> not planned: no session is open and managed_grafana is session (its workspace exists only in a session)`.

### 3. Giới hạn plan CI

- `aws/gitops/<env>` không plan trên CI: API EKS chỉ qua tunnel, cluster chỉ có trong buổi. Phủ offline của nó là `make inventory-check`,
  `make test`.
- Plan dựng không thấy lỗi chỉ lộ lúc apply: quota, giá trị API từ chối lúc tạo, xác minh account CloudFront, tên trùng, thứ tự tạo.
- Cờ `managed_grafana` `always` (hay khoá env vắng) mà `aws/accounts/<env>` chưa apply với cờ đó: Plan dựng đỏ `ParameterNotFound` ở
  `data.aws_ssm_parameter.grafana_workspace` (`envs/<env>/baseline.tf`), như lượt plan của chính PR đổi cờ. Đây là giới hạn, hết khi root
  account apply.

### 4. Phạm vi đọc của role plan

State rỗng nên không có resource để refresh: Plan dựng chỉ đọc data source của root env (như workspace AMP, log group, zone Route 53,
repo ECR, chính sách CloudFront có sẵn, AZ). Tập đó nằm trong kiểm kê refresh của 0076 §6, vốn đã phủ root env lúc buổi mở. Role
`svp-ci-terraform-plan`, tập Deny và **Environment plan** không đổi.

### Hệ quả

- Tốt: lỗi lúc plan của root env, cả phần riêng của prd, lộ trên PR giữa các buổi; buổi prd bớt một nguồn lỗi tốn tiền; không quyền, secret
  hay việc tay mới.
- Xấu: mỗi PR đổi `aws/` khi env đã bật plan thêm một plan dài (mọi resource của root env là `create`), tóm tắt dài, quá trần
  comment thì comment chỉ còn số đếm; role chỉ đọc đọc thêm data source của account mỗi lượt giữa buổi (ARN, tên, cấu hình, không dữ
  liệu workload); khoá media trong plan là khoá dùng một lần trong lượt, nên dòng của nó không nói gì về khoá thật của buổi.
- Xem lại khi: root env thêm data source đọc tài nguyên chỉ có trong buổi (thêm ngoại lệ như §2, hay đổi cờ); plan dựng của một env quá
  phiên 1 giờ của role; có cách plan `aws/gitops/<env>` không cần cluster.

## Xác nhận

- Kiểm tĩnh: `make ci-plan-test` của `svp-infra` (lệnh giả): state rỗng plan root env với `-var-file` khoá dùng một lần khớp validation
  của `aws/envs/prd/variables.tf`, heading đúng chữ, không `PRIVATE KEY` ở log hay tóm tắt; `managed_grafana` `session` không plan, notice
  đúng chữ; state có resource giữ hành vi cũ.
- Account thật: lượt Plan dựng của `prd` trên PR hiện thực, người học duyệt **Environment plan** và đọc mục `## prd` của comment.

## Hiện thực ở

- `svp-infra`: [`ci/terraform-plan.sh`](https://github.com/anhnvcoder/svp-infra/blob/main/ci/terraform-plan.sh)
  (hàm `plan`: §1, §2; `skipped_root`: §3),
  [`ci/terraform-plan-test.sh`](https://github.com/anhnvcoder/svp-infra/blob/main/ci/terraform-plan-test.sh),
  [`ci/testdata/`](https://github.com/anhnvcoder/svp-infra/tree/main/ci/testdata),
  [`docs/reference/ci.md`](https://github.com/anhnvcoder/svp-infra/blob/main/docs/reference/ci.md) (mục Root được plan).

## Nguồn

- Terraform, `terraform plan`: <https://developer.hashicorp.com/terraform/cli/commands/plan>
- OpenSSL, `openssl-genpkey`: <https://docs.openssl.org/3.0/man1/openssl-genpkey/>

## Thông tin thêm

Chỉnh §7 của [0076](0076-terraform-plan-infracost-pr.md) (root env plan được cả khi state rỗng).
