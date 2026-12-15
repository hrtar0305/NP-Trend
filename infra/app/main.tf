terraform {
  required_version = "1.17.3"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # 버킷 이름은 -backend-config 로 넘긴다 (make init).
  backend "s3" {
    key          = "app/terraform.tfstate"
    region       = "ap-northeast-2"
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region = "ap-northeast-2"

  default_tags {
    tags = {
      Project   = "Readerboard"
      ManagedBy = "terraform"
    }
  }
}

# CloudFront 용 WAF(CLOUDFRONT 범위)는 us-east-1 에만 있다.
# default_tags 를 두지 않는다: novelflow-web-plan 은 Free 요금제에 딸린 ACL 이라 태그를 web.tf 에 직접 적는다(바뀌는 것이 눈에 보이게).
provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"
}

# make 가 만드는 infra/build/packages.tfvars.json 의 키 (build.py 가 씀)
variable "packages" {
  type    = any
  default = {}
}

# 공개값(사이트 JS 번들에 실림), terraform.tfvars 에 둔다.
variable "algolia_app_id" {
  type = string
}

# 계정 ID · 리전은 실행 때만 안다 — 코드에 박지 않는다(공개 리포).
data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

locals {
  acct = data.aws_caller_identity.current.account_id
  # bootstrap 의 권한 경계 — 이 스택의 역할에 모두 단다(CI 배포 역할은 경계가 달린 역할에만 정책을 쓸 수 있다)
  boundary_arn = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/readerboard-boundary"
  region       = data.aws_region.current.region
}
