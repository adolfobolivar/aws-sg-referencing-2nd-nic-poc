# Second NIC / Security Group Referencing PoC

Proof of concept covering two topics on AWS:

1. **Security group referencing** — controlling traffic between EC2 instances using SG identity instead of CIDR ranges.
2. **Second ENI** — attaching a second network interface from a non-RFC-1918 subnet and verifying that traffic sourced from both the primary and secondary NIC is permitted purely through SG membership.

---

## Topology

```
                  ┌──────────────────────────────────────────────────────────────┐
                  │  VPC: poc-vpc  (10.0.0.0/16)                                 │
                  │  Secondary CIDR: 168.86.128.0/22  (non-RFC-1918)             │
                  │                                                               │
                  │  ┌─────────────────────────────┐  ┌────────────────────────┐ │
                  │  │  us-east-1a                  │  │  us-east-1b            │ │
                  │  │                              │  │                        │ │
                  │  │  subnet1: 10.0.0.0/24        │  │  subnet2: 10.0.2.0/24  │ │
                  │  │  ┌───────────────────────┐   │  │  ┌─────────────────┐  │ │
                  │  │  │  poc-server-1          │   │  │  │  poc-server-2   │  │ │
                  │  │  │                        │   │  │  │                 │  │ │
                  │  │  │  eth0  10.0.0.198      │──────────  eth0  10.0.2.17│  │ │
                  │  │  │  [poc-sg] ✓            │   │  │  │  [poc-sg] ✓    │  │ │
                  │  │  │                        │   │  │  └─────────────────┘  │ │
                  │  │  │  eth1  168.86.128.15 ──────────────────────────────►  │ │
                  │  │  │  [poc-sg] ✓            │   │  └────────────────────────┘ │
                  │  │  └───────────────────────┘   │                           │
                  │  │                              │  subnet-secondary          │
                  │  │                              │  168.86.128.0/24           │
                  │  └─────────────────────────────┘                            │
                  │                                                               │
                  │  Route table: 0.0.0.0/0 -> IGW  (all 3 subnets)             │
                  └──────────────────────────────────────────────────────────────┘
```

**Three ENIs, one security group:**

| Interface | Instance | Private IP | Subnet | SG member |
|---|---|---|---|---|
| eth0 | poc-server-1 | 10.0.0.198 | 10.0.0.0/24 (RFC 1918) | poc-sg |
| eth1 | poc-server-1 | 168.86.128.15 | 168.86.128.0/24 (non-RFC-1918) | poc-sg |
| eth0 | poc-server-2 | 10.0.2.17 | 10.0.2.0/24 (RFC 1918) | poc-sg |

---

## Security Group: poc-sg

### Key rule — SG self-referencing

```hcl
resource "aws_vpc_security_group_ingress_rule" "sg_self" {
  security_group_id            = aws_security_group.poc.id
  referenced_security_group_id = aws_security_group.poc.id  # source = SG members
  ip_protocol                  = "-1"
}
```

This single rule allows **all traffic between any ENI that is a member of poc-sg**, regardless of which subnet or CIDR that ENI belongs to. There are no IP ranges involved. When an ENI is added to poc-sg it is automatically trusted by all other members — including ENIs from non-RFC-1918 address space.

### Full inbound rules

| Rule | Protocol | Port | Source |
|---|---|---|---|
| sg_self | All | All | poc-sg (SG referencing) |
| http | TCP | 80 | 0.0.0.0/0 |
| ssh | TCP | 22 | 0.0.0.0/0 |
| icmp | ICMP | All | 0.0.0.0/0 |
| traceroute_udp | UDP | 33434-33534 | 0.0.0.0/0 |

---

## Secondary CIDR — non-RFC-1918 address space

AWS allows associating additional CIDR blocks to a VPC beyond the primary RFC-1918 range. In this PoC the secondary CIDR `168.86.128.0/22` is a publicly-routable range configured as a VPC CIDR. The subnet `168.86.128.0/24` carved from it behaves identically to any private subnet inside the VPC — routing, SG rules, and ENI attachment all work the same way. The address range itself is irrelevant to whether SG referencing works; what matters is SG membership.

---

## Test Results

### Test 1 — SG referencing via primary NIC (eth0)

Request sourced from `10.0.0.198` (eth0, RFC 1918 subnet) to server-2 private IP:

```
[ec2-user@ip-10-0-0-198 ~]$ curl --interface 10.0.0.198 http://10.0.2.17
<pre>
 _____________________________________
/ Server 2 | AZ: us-east-1b | Subnet: \
\ 10.0.2.0/24                         /
 -------------------------------------
        \   ^__^
         \  (oo)\_______
            (__)\       )\/\
                ||----w |
                ||     ||
</pre>
```

### Test 2 — SG referencing via second NIC (eth1, non-RFC-1918)

Request sourced from `168.86.128.15` (eth1, non-RFC-1918 subnet) to the same server-2 private IP:

```
[ec2-user@ip-10-0-0-198 ~]$ curl --interface 168.86.128.15 http://10.0.2.17
<pre>
 _____________________________________
/ Server 2 | AZ: us-east-1b | Subnet: \
\ 10.0.2.0/24                         /
 -------------------------------------
        \   ^__^
         \  (oo)\_______
            (__)\       )\/\
                ||----w |
                ||     ||
</pre>
```

### Server-2 nginx access log (ground truth)

Captured on server-2 while both requests were sent from server-1. The log shows the actual source IP as seen by the receiving instance, confirming which NIC originated each request:

```
[ec2-user@ip-10-0-2-17 ~]$ sudo tail -f /var/log/nginx/access.log
10.0.0.198    - - [15/Mar/2026:23:34:31 +0000] "GET / HTTP/1.1" 200 294 "-" "curl/8.17.0" "-"
10.0.0.198    - - [15/Mar/2026:23:38:42 +0000] "GET / HTTP/1.1" 200 294 "-" "curl/8.17.0" "-"
168.86.128.15 - - [15/Mar/2026:23:42:04 +0000] "GET / HTTP/1.1" 200 294 "-" "curl/8.17.0" "-"
```

The first two entries originate from `10.0.0.198` (eth0). The third entry originates from `168.86.128.15` (eth1, non-RFC-1918). Server-2 received and responded to all three with HTTP 200.

---

### What these tests prove

Both requests reached server-2 and received a valid response. The source IPs (`10.0.0.198` and `168.86.128.15`) come from completely different subnets and CIDR ranges. Server-2 did not have an explicit inbound rule for either of those ranges. Traffic was permitted solely because **all three ENIs are members of poc-sg** and the `sg_self` rule grants full access to any SG member.

This demonstrates that:
- SG referencing works across different subnets and AZs.
- A non-RFC-1918 secondary CIDR can be attached to a VPC and used for ENIs without any special treatment.
- Adding an ENI to a security group is sufficient to grant it the same trust level as all other members — no CIDR updates required.

---

## eth1 Policy-Based Routing (manual step post-boot)

By default, Linux sends all outbound traffic via the default route on `eth0` regardless of which interface received the traffic. To make `eth1` respond via `eth1` for inbound sessions, configure policy-based routing on server-1 after boot:

```bash
ETH1_IP=168.86.128.15
ETH1_GW=168.86.128.1

echo "200 eth1" | sudo tee -a /etc/iproute2/rt_tables
sudo ip route add default via $ETH1_GW dev ens6 table eth1
sudo ip rule add from $ETH1_IP lookup eth1
```

Without this, return traffic from eth1 egresses via eth0, breaking any session that arrived on eth1 from an external source.

---

## Terraform Commands

```bash
terraform init
terraform plan
terraform apply
terraform output
terraform destroy
```

---

## Files

| File | Purpose |
|---|---|
| main.tf | All infrastructure — VPC, subnets, SG, EC2, ENI, outputs |
| secrets.yaml | AWS credentials (gitignored, never commit) |
| poc-key.pem | Generated SSH private key (gitignored) |
| .gitignore | Excludes secrets, key, state files, and Terraform cache |


Proof of concept covering two topics on AWS:

1. **Security group referencing** — controlling traffic between EC2 instances using SG identity instead of CIDR ranges.
2. **Second ENI** — attaching a second network interface to an EC2 instance from a different subnet/CIDR and verifying source-IP-based traffic routing.

---

## Topology

```
                          ┌─────────────────────────────────────────────────────────┐
                          │  VPC: poc-vpc  (10.0.0.0/16)                            │
                          │  Secondary CIDR: 168.86.128.0/22                        │
                          │                                                          │
                          │  ┌────────────────────────┐  ┌────────────────────────┐ │
                          │  │  us-east-1a             │  │  us-east-1b            │ │
                          │  │                         │  │                        │ │
                          │  │  subnet1                │  │  subnet2               │ │
                          │  │  10.0.0.0/24            │  │  10.0.2.0/24           │ │
                          │  │  ┌─────────────────┐    │  │  ┌─────────────────┐  │ │
                          │  │  │  poc-server-1   │    │  │  │  poc-server-2   │  │ │
                          │  │  │  t3.micro        │    │  │  │  t3.micro       │  │ │
                          │  │  │  eth0            │    │  │  │  eth0           │  │ │
                          │  │  │  10.0.0.198      │◄───┼──┼──│  10.0.2.17      │  │ │
                          │  │  │  [poc-sg]        │    │  │  │  [poc-sg]       │  │ │
                          │  │  │                  │    │  │  └─────────────────┘  │ │
                          │  │  │  eth1            │    │  └────────────────────────┘ │
                          │  │  │  168.86.128.15   │    │                          │
                          │  │  │  [poc-sg]        │    │  subnet-secondary        │
                          │  │  └─────────────────┘    │  168.86.128.0/24         │
                          │  └────────────────────────┘                            │
                          │                                                          │
                          │  Internet Gateway: poc-igw                               │
                          │  Route table: 0.0.0.0/0 -> poc-igw (all 3 subnets)      │
                          └─────────────────────────────────────────────────────────┘
                                         |              |
                              44.223.4.20 (pub)   98.81.194.135 (pub)
                              server-1                server-2
```

---

## Resources

| Resource | Name | Value |
|---|---|---|
| VPC | poc-vpc | 10.0.0.0/16 |
| Secondary VPC CIDR | - | 168.86.128.0/22 |
| Subnet 1 | poc-subnet-1-us-east-1a | 10.0.0.0/24 — us-east-1a |
| Subnet 2 | poc-subnet-2-us-east-1b | 10.0.2.0/24 — us-east-1b |
| Subnet secondary | poc-subnet-secondary | 168.86.128.0/24 — us-east-1a |
| Internet Gateway | poc-igw | attached to poc-vpc |
| Route table | poc-rt-public | 0.0.0.0/0 → poc-igw, associated to all 3 subnets |
| Security group | poc-sg | see rules below |
| Server 1 | poc-server-1 | t3.micro, AL2023, nginx+cowsay |
| Server 2 | poc-server-2 | t3.micro, AL2023, nginx+cowsay |
| Second ENI | poc-server1-eth1 | 168.86.128.15 in subnet-secondary |

---

## Security Group: poc-sg

### Inbound rules

| Rule | Protocol | Port | Source | Purpose |
|---|---|---|---|---|
| sg_self | All | All | poc-sg (self) | SG referencing — full mesh between all members |
| http | TCP | 80 | 0.0.0.0/0 | Public HTTP access |
| ssh | TCP | 22 | 0.0.0.0/0 | SSH access |
| icmp | ICMP | All | 0.0.0.0/0 | Ping and ICMP traceroute |
| traceroute_udp | UDP | 33434-33534 | 0.0.0.0/0 | UDP traceroute |

### Outbound rules

| Rule | Protocol | Destination |
|---|---|---|
| all_outbound | All | 0.0.0.0/0 |

### How SG referencing works here

The `sg_self` rule uses `referenced_security_group_id` instead of a CIDR. This means:
- Any ENI that is a **member of poc-sg** is automatically allowed to send traffic to any other poc-sg member.
- server-1 (eth0), server-1 (eth1), and server-2 (eth0) are all poc-sg members.
- No IP ranges need to be updated when instances are added, replaced, or scaled.
- This is the AWS-native alternative to maintaining CIDR-based allow lists between application tiers.

---

## EC2 Instances

### poc-server-1

| Property | Value |
|---|---|
| Public IP | 44.223.4.20 |
| eth0 private IP | 10.0.0.198 (subnet 10.0.0.0/24, us-east-1a) |
| eth1 private IP | 168.86.128.15 (subnet 168.86.128.0/24, us-east-1a) |
| OS | Amazon Linux 2023 |
| Web server | nginx on port 80 |

### poc-server-2

| Property | Value |
|---|---|
| Public IP | 98.81.194.135 |
| eth0 private IP | 10.0.2.17 (subnet 10.0.2.0/24, us-east-1b) |
| OS | Amazon Linux 2023 |
| Web server | nginx on port 80 |

---

## SSH Access

```bash
# From the project directory:
ssh -i poc-key.pem ec2-user@44.223.4.20   # server 1
ssh -i poc-key.pem ec2-user@98.81.194.135  # server 2
```

---

## Test Results

### Public HTTP access (port 80)

```bash
curl http://44.223.4.20   # server 1
curl http://98.81.194.135  # server 2
```

### SG referencing — private cross-instance HTTP (key test)

From server-1, curl server-2 using its private IP. Traffic stays inside the VPC and is allowed by the `sg_self` rule, not by CIDR:

```bash
[ec2-user@ip-10-0-0-198 ~]$ curl --interface 10.0.0.198 http://10.0.2.17
<pre>
 _____________________________________
/ Server 2 | AZ: us-east-1b | Subnet: \
\ 10.0.2.0/24                         /
 -------------------------------------
        \   ^__^
         \  (oo)\_______
            (__)\       )\/\
                ||----w |
                ||     ||
</pre>
```

This confirms:
- Server-1 reached server-2 over private IPs across two different AZs and subnets.
- The SG self-referencing rule permitted the traffic without any CIDR rule.

### Second NIC source IP verification

Force traffic out of each interface and observe the source IP in server-2's nginx access log:

```bash
# On server-2 (watch incoming requests):
sudo tail -f /var/log/nginx/access.log

# On server-1 (send from each NIC separately):
curl --interface 10.0.0.198   http://10.0.2.17   # source: eth0
curl --interface 168.86.128.15 http://10.0.2.17  # source: eth1
```

The access log on server-2 will show two different source IPs, confirming that requests originated from different NICs.

---

## eth1 Policy-Based Routing (manual step post-boot)

By default, Linux sends all outbound traffic via the default route on `eth0` regardless of which interface received the traffic. To make `eth1` respond via `eth1`, configure policy-based routing on server-1 after boot:

```bash
# Identify eth1 gateway (first host in its subnet)
ETH1_IP=168.86.128.15
ETH1_GW=168.86.128.1

# Register a named routing table for eth1
echo "200 eth1" | sudo tee -a /etc/iproute2/rt_tables

# Add default route in the eth1 table
sudo ip route add default via $ETH1_GW dev ens6 table eth1

# Add policy rule: traffic sourced from eth1 IP uses the eth1 table
sudo ip rule add from $ETH1_IP lookup eth1
```

Without this, return traffic from eth1 egresses via eth0, breaking any session that arrived on eth1 from an external source.

---

## Terraform Commands

```bash
# Initial setup
terraform init

# Preview changes
terraform plan

# Apply
terraform apply

# Show outputs
terraform output

# Destroy all resources
terraform destroy
```

---

## Files

| File | Purpose |
|---|---|
| main.tf | All infrastructure — VPC, subnets, SG, EC2, ENI, outputs |
| secrets.yaml | AWS credentials (gitignored, never commit) |
| poc-key.pem | Generated SSH private key (gitignored) |
| .gitignore | Excludes secrets, key, state files, and Terraform cache |
