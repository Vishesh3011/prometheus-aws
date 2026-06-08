variable "region" {
  description = "AWs region"
  type        = string
  default     = "ap-southeast-2"
}

variable "cluster_name" {
  description = "EKS Cluster name"
  type        = string
  default     = "prometheus-cluster"
}

variable "node_instance_type" {
  description = "EC2 instance type for Worker Nodes"
  type        = string
  default     = "t3.small"
}
