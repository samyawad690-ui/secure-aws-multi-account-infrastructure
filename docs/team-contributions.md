# Team Roles & Contributions
## Secure AWS Cloud Infrastructure Project

### 1. Samy Awad – Team Leader & Infrastructure Integration

**Role:** Team Leader

**Responsibilities and Contributions:**
- Organized the project tasks and distributed responsibilities among the five team members.
- Managed the GitHub repository and coordinated team contributions.
- Prepared the Terraform project structure and managed the overall infrastructure workflow.
- Configured and managed team IAM access and permissions.
- Integrated the different infrastructure components into one AWS environment.
- Managed Terraform initialization, planning, and deployment.
- Reviewed deployment errors and fixed the SNS Topic Policy issue in `monitoring.tf`.
- Configured the approved public IP access for the Application Load Balancer.
- Verified the deployed infrastructure and confirmed that the application was accessible through the ALB.
- Managed commits, code updates, and pushing the final changes to GitHub.

**Main Deliverables:**
- Team coordination and project integration.
- Terraform deployment management.
- IAM team access management.
- GitHub repository management.
- Final deployment verification and troubleshooting.

---

### 2. Mohamed Ayad – Network Engineer

**Role:** Network Infrastructure

**Responsibilities and Contributions:**
- Designed and implemented the VPC network infrastructure using Terraform.
- Configured the VPC with CIDR block `10.0.0.0/16`.
- Created public, application, and database subnets across two Availability Zones.
- Configured route tables and network routing.
- Configured the Internet Gateway for public connectivity.
- Implemented Network ACLs to control subnet-level traffic.
- Created Security Groups to control communication between infrastructure layers.
- Configured optional NAT Gateway and VPC endpoints to support different connectivity requirements while considering AWS costs.
- Configured network traffic rules between the ALB, application, and database layers.

**Main Deliverables:**
- `network.tf`
- VPC and subnet architecture.
- Route tables and Internet Gateway.
- Network ACLs and network-level traffic controls.
- Network connectivity configuration.

---

### 3. Moaaz Ehab – Compute Engineer

**Role:** Compute Infrastructure

**Responsibilities and Contributions:**
- Worked on the application hosting infrastructure using Terraform.
- Configured the Application Load Balancer (ALB).
- Created the Target Group and HTTP listener on port 80.
- Configured the EC2 Launch Template.
- Configured the EC2 instance to run the demo application on port 8080.
- Configured the Auto Scaling Group with minimum, desired, and maximum capacity.
- Connected the application layer to the network Security Groups.
- Configured health checks to monitor the application instance.
- Used an encrypted EBS root volume and required IMDSv2 for EC2 metadata access.

**Main Deliverables:**
- `compute.tf`
- Application Load Balancer.
- Target Group and Listener.
- EC2 Launch Template.
- Auto Scaling Group.
- Demo application hosting configuration.

---

### 4. Kareem Hamdi – Database Engineer

**Role:** Database Infrastructure

**Responsibilities and Contributions:**
- Worked on the database infrastructure using Terraform.
- Configured an Amazon RDS MySQL database.
- Configured the database instance and storage settings.
- Created and configured the database parameter group.
- Enabled the `require_secure_transport` parameter to require encrypted database connections.
- Configured database access through the database Security Group.
- Restricted database access to the application layer on port 3306.
- Configured database storage encryption and automated backups.

**Main Deliverables:**
- `data.tf`
- Amazon RDS MySQL configuration.
- Database parameter group.
- Database network access restrictions.
- Storage encryption and backup configuration.

---

### 5. Haitham Mohamed – Security & Monitoring Engineer

**Role:** Security and Monitoring

**Responsibilities and Contributions:**
- Worked on the security configuration of the AWS infrastructure.
- Configured security-related IAM policies and permissions.
- Worked on securing infrastructure access and communication.
- Configured Amazon S3 logging bucket security settings.
- Configured S3 public access blocking, encryption, and versioning.
- Configured the CloudTrail audit trail to record AWS account activity.
- Configured SNS notifications for infrastructure alerts.
- Worked on monitoring and alerting configurations using Terraform.
- Added security controls to the logging bucket, including HTTPS-only access and lifecycle rules.

**Main Deliverables:**
- `security.tf`
- `monitoring.tf`
- S3 audit logging bucket security.
- CloudTrail configuration.
- SNS notification configuration.
- Security and monitoring policies.

---

## Team Collaboration & Workflow

1. Each member worked on the infrastructure area assigned to them.
2. Terraform was used to define and manage the AWS infrastructure.
3. GitHub was used to manage code contributions and project changes.
4. The team leader reviewed and integrated the different components.
5. Terraform Plan was used to review infrastructure changes before deployment.
6. The team leader managed the final deployment and verification.

## Project Implementation Scope

The project was implemented in **one shared AWS account**, not a multi-account AWS Organizations environment.

Each team member was responsible for a specific infrastructure layer, and all components were integrated into one AWS environment.

## Current Implementation Notes

- The demo application is accessible through the Application Load Balancer.
- The RDS database is deployed and configured to require TLS connections.
- The application demo does not currently perform an actual MySQL database connection.
- The Auto Scaling Group is configured, but no dynamic scaling policy is currently implemented.
- HTTPS, VPC Flow Logs, and ALB Access Logs are not currently enabled.

