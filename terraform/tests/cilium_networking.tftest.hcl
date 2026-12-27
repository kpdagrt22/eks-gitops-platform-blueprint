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
}

run "plans_cilium_eni_pod_networking" {
  command = plan

  assert {
    condition     = aws_vpc_ipv4_cidr_block_association.cilium_pods.cidr_block == "10.21.0.0/16"
    error_message = "Cilium pod networking should add the configured secondary CIDR."
  }

  assert {
    condition     = aws_subnet.cilium_pods["ap-south-1a"].cidr_block == "10.21.0.0/20"
    error_message = "The first pod subnet should be the first /20 in the pod CIDR."
  }

  assert {
    condition     = aws_subnet.cilium_pods["ap-south-1b"].cidr_block == "10.21.16.0/20"
    error_message = "The second pod subnet should be the second /20 in the pod CIDR."
  }

  assert {
    condition     = aws_subnet.cilium_pods["ap-south-1a"].availability_zone == "ap-south-1a" && aws_subnet.cilium_pods["ap-south-1b"].availability_zone == "ap-south-1b"
    error_message = "Each Cilium pod subnet should be placed beside the private subnet in the same Availability Zone."
  }

  assert {
    condition     = aws_subnet.cilium_pods["ap-south-1a"].tags["cilium.io/pod-subnet"] == "true" && aws_subnet.cilium_pods["ap-south-1b"].tags["cilium.io/pod-subnet"] == "true"
    error_message = "Cilium selects pod subnets by the cilium.io/pod-subnet tag."
  }

  assert {
    condition     = aws_route_table_association.cilium_pods["ap-south-1a"].route_table_id == "rtb-private-a" && aws_route_table_association.cilium_pods["ap-south-1b"].route_table_id == "rtb-private-b"
    error_message = "Pod subnets should reuse the private route tables, including the S3 gateway endpoint."
  }

  assert {
    condition     = aws_eks_pod_identity_association.cilium_operator.namespace == "kube-system" && aws_eks_pod_identity_association.cilium_operator.service_account == "cilium-operator"
    error_message = "Cilium operator should receive EC2 permissions through its kube-system/cilium-operator Pod Identity association."
  }

  assert {
    condition     = aws_iam_role.cilium_operator.name == "eks-gitops-dev-cilium-operator"
    error_message = "Cilium operator role should follow the platform name prefix."
  }
}

run "rejects_a_pod_cidr_too_small_for_two_slash_20_subnets" {
  command = plan

  variables {
    cilium_pod_cidr_block = "10.21.0.0/20"
  }

  expect_failures = [var.cilium_pod_cidr_block]
}
