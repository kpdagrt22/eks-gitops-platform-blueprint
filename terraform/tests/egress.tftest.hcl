mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }

  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
      arn        = "arn:aws:iam::123456789012:root"
      user_id    = "AIDAEXAMPLE"
    }
  }

  mock_data "aws_region" {
    defaults = {
      name   = "ap-south-1"
      region = "ap-south-1"
    }
  }

  mock_data "aws_availability_zones" {
    defaults = {
      names = ["ap-south-1a", "ap-south-1b"]
    }
  }

  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{}"
    }
  }

  mock_data "aws_iam_session_context" {
    defaults = {
      issuer_arn = "arn:aws:iam::123456789012:role/operator"
    }
  }
}

mock_provider "random" {}
mock_provider "tls" {}
mock_provider "time" {}
mock_provider "cloudinit" {}
mock_provider "null" {}

override_data {
  target = data.aws_subnet.private["subnet-aaaa1111"]
  values = {
    availability_zone = "ap-south-1a"
    cidr_block        = "10.20.2.0/24"
    id                = "subnet-aaaa1111"
    vpc_id            = "vpc-0123456789abcdef0"
  }
}

override_data {
  target = data.aws_subnet.private["subnet-bbbb2222"]
  values = {
    availability_zone = "ap-south-1b"
    cidr_block        = "10.20.3.0/24"
    id                = "subnet-bbbb2222"
    vpc_id            = "vpc-0123456789abcdef0"
  }
}

override_data {
  target = data.aws_route_table.private["ap-south-1a"]
  values = {
    id = "rtb-private-a"
  }
}

override_data {
  target = data.aws_route_table.private["ap-south-1b"]
  values = {
    id = "rtb-private-b"
  }
}

variables {
  aws_region                           = "ap-south-1"
  environment                          = "dev"
  name_prefix                          = "eks-gitops"
  vpc_id                               = "vpc-0123456789abcdef0"
  vpc_cidr_block                       = "10.20.0.0/16"
  public_subnet_ids                    = ["subnet-cccc3333", "subnet-dddd4444"]
  private_subnet_ids                   = ["subnet-aaaa1111", "subnet-bbbb2222"]
  kms_key_arn                          = "arn:aws:kms:ap-south-1:123456789012:key/11111111-1111-1111-1111-111111111111"
  cluster_endpoint_public_access       = false
  cluster_endpoint_public_access_cidrs = []
  interface_endpoint_ids = {
    "ecr.api" = "vpce-00000000000000001"
    "ecr.dkr" = "vpce-00000000000000002"
    "sts"     = "vpce-00000000000000003"
  }
  additional_interface_endpoints = ["eks", "ec2"]
  egress_mode                    = "nat"
  nat_allowed_cidrs              = ["0.0.0.0/0"]
}

run "nat_mode_creates_gateway_and_routes_private_tables" {
  command = plan

  assert {
    condition     = length(aws_eip.nat) == 1 && length(aws_nat_gateway.main) == 1
    error_message = "NAT mode should allocate one Elastic IP and one NAT Gateway."
  }

  assert {
    condition     = aws_nat_gateway.main[0].subnet_id == "subnet-cccc3333"
    error_message = "The NAT Gateway should live in the first public subnet."
  }

  assert {
    condition     = length(aws_route.private_to_nat) == 2
    error_message = "One NAT route per private route table should be created for the allowed CIDR."
  }

  assert {
    condition     = aws_route.private_to_nat["ap-south-1a:0.0.0.0/0"].route_table_id == "rtb-private-a" && aws_route.private_to_nat["ap-south-1b:0.0.0.0/0"].route_table_id == "rtb-private-b"
    error_message = "NAT routes should use the existing private route tables, so Cilium pod subnets inherit them."
  }

  assert {
    condition     = length(aws_ecr_pull_through_cache_rule.mirror) == 0
    error_message = "NAT mode should not create mirror mode ECR pull-through cache rules."
  }
}

run "nat_mode_only_routes_the_listed_targets" {
  command = plan

  variables {
    nat_allowed_cidrs = ["140.82.112.0/20", "192.30.252.0/22"]
  }

  assert {
    condition     = length(aws_route.private_to_nat) == 4
    error_message = "Each allowed CIDR should get one route in each of the two private route tables."
  }

  assert {
    condition     = aws_route.private_to_nat["ap-south-1a:140.82.112.0/20"].destination_cidr_block == "140.82.112.0/20"
    error_message = "The route destination should come from nat_allowed_cidrs."
  }
}

run "mirror_mode_has_no_nat_and_creates_pull_through_cache_rules" {
  command = plan

  variables {
    egress_mode = "mirror"
  }

  assert {
    condition     = length(aws_eip.nat) == 0 && length(aws_nat_gateway.main) == 0 && length(aws_route.private_to_nat) == 0
    error_message = "Mirror mode should create no NAT Gateway or public routes."
  }

  assert {
    condition     = length(aws_ecr_pull_through_cache_rule.mirror) == 3
    error_message = "Mirror mode should create the default unauthenticated ECR pull-through cache rules."
  }

  assert {
    condition     = aws_ecr_pull_through_cache_rule.mirror["public-ecr"].upstream_registry_url == "public.ecr.aws" && aws_ecr_pull_through_cache_rule.mirror["kubernetes"].upstream_registry_url == "registry.k8s.io" && aws_ecr_pull_through_cache_rule.mirror["quay"].upstream_registry_url == "quay.io"
    error_message = "Pull-through rules should target their configured upstream registries."
  }
}

run "mirror_mode_supports_authenticated_upstreams" {
  command = plan

  variables {
    egress_mode = "mirror"
    mirror_registries = {
      "ghcr" = {
        upstream_registry_url = "ghcr.io"
        credential_arn        = "arn:aws:secretsmanager:ap-south-1:123456789012:secret:ecr-pullthroughcache/ghcr"
      }
      "public-ecr" = {
        upstream_registry_url = "public.ecr.aws"
      }
    }
  }

  assert {
    condition     = aws_ecr_pull_through_cache_rule.mirror["ghcr"].credential_arn == "arn:aws:secretsmanager:ap-south-1:123456789012:secret:ecr-pullthroughcache/ghcr"
    error_message = "Authenticated upstreams should pass their Secrets Manager credential ARN to the pull-through cache rule."
  }

  assert {
    condition     = aws_ecr_pull_through_cache_rule.mirror["public-ecr"].credential_arn == null
    error_message = "Unauthenticated upstreams should leave credential_arn unset."
  }
}

run "rejects_an_unknown_egress_mode" {
  command = plan

  variables {
    egress_mode = "public"
  }

  expect_failures = [var.egress_mode]
}
