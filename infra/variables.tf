variable "aws_region" {
  description = "AWS region for all resources"
  type        = string
  default     = "eu-central-1"
}

variable "project_name" {
  description = "Project name used in tags and resource naming"
  type        = string
  default     = "k8s-gitops-platform-reference"
}

variable "environment" {
  description = "Environment name for tags"
  type        = string
  default     = "dev"
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
  default     = "10.42.0.0/16"
}

variable "private_subnet_cidrs" {
  description = "Three private subnet CIDRs for Kubernetes nodes"
  type        = list(string)
  default     = ["10.42.10.0/24", "10.42.20.0/24", "10.42.30.0/24"]

  validation {
    condition     = length(var.private_subnet_cidrs) == 3
    error_message = "Exactly three private subnet CIDRs are required."
  }
}

variable "public_subnet_cidr" {
  description = "Public subnet CIDR used for NAT gateway"
  type        = string
  default     = "10.42.100.0/24"
}

variable "enable_public_k8s_api" {
  description = "Expose Kubernetes API through an internet-facing NLB"
  type        = bool
  default     = false
}

variable "enable_public_ingress" {
  description = "Expose the public gateway traffic through an internet-facing NLB"
  type        = bool
  default     = false
}

variable "lb_public_subnet_cidrs" {
  description = "Public subnet CIDRs used by internet-facing NLBs"
  type        = list(string)
  default     = ["10.42.101.0/24", "10.42.102.0/24"]

  validation {
    condition     = length(var.lb_public_subnet_cidrs) >= 2 && length(var.lb_public_subnet_cidrs) <= 3
    error_message = "Kubernetes API NLB requires 2-3 public subnet CIDRs."
  }
}

variable "ingress_allowed_cidrs" {
  description = "CIDRs allowed to access the public gateway through the NLB"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "ingress_nodeport_http" {
  description = "Backend host port for the Cilium Gateway listener. Public NLB listens on :80 and forwards here."
  type        = number
  default     = 30080

  validation {
    condition     = var.ingress_nodeport_http >= 1 && var.ingress_nodeport_http <= 65535
    error_message = "ingress_nodeport_http must be a valid TCP port."
  }
}

variable "allowed_admin_cidrs" {
  description = "CIDRs allowed for administrative access"
  type        = list(string)
  default     = []
}

variable "enable_ssh_from_admin_cidrs" {
  description = "Enable SSH ingress from allowed_admin_cidrs"
  type        = bool
  default     = false
}

variable "control_plane_instance_type" {
  description = "EC2 instance type for control-plane nodes"
  type        = string
  default     = "t3.large"
}

variable "worker_instance_type" {
  description = "EC2 instance type for worker nodes"
  type        = string
  default     = "t3.large"
}

variable "root_volume_size_gb" {
  description = "Root EBS volume size in GiB"
  type        = number
  default     = 40
}

variable "ceph_osd_volume_size_gb" {
  description = "Ceph OSD EBS volume size in GiB for each worker node"
  type        = number
  default     = 5
}

variable "ssh_key_name" {
  description = "Optional EC2 key pair name for SSH access"
  type        = string
  default     = null
}

variable "ami_id" {
  description = "Optional explicit AMI ID. If null, latest Ubuntu 22.04 LTS is used."
  type        = string
  default     = null
}
