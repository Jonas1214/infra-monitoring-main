# ALM Monitoring Prototype

Monitoring prototype for a self-hosted GitLab CE environment, built and evaluated for the B.Sc. thesis ALM Monitoring (Jonas David Konzett, University of Innsbruck, Department of Computer Science, 2026), in cooperation with OMICRON electronics GmbH.

This prototype collects metrics with Prometheus and logs with Loki on the host infrastructure, the GitLab application, and an ephemeral CI runner fleet. Grafana is used for visualization. All virtual machines are built with Packer and provisioned with Ansible on VMware Workstation. Test protocols and screenshots of the fault-injection evaluation chapter are also present.

This prototype only ever ran inside a local VMware NAT network and is not meant for production use.

## Monitoring stack
 
| Component | Role in the prototype |
|---|---|
| Prometheus | Pulls all metrics every 15 s and evaluates the alert rules |
| Alertmanager | Sends alerts to a GitLab HTTP alert integration |
| Loki, Promtail | Promtail ships the log files and the systemd journal to Loki |
| Grafana | One dashboard per layer, over both metrics and logs |
| Node Exporter | Host metrics on every VM and every ephemeral runner |
| GitLab Web Exporter | GitLab application metrics (bundled with GitLab) |

## Building it
 
The full instructions are in [`Prototype/README.md`](Prototype/README.md).

## Evalutaion
The thesis numbers the scenarios by layer. P for the host infrastructure (USE Method), W for the GitLab application (Four Golden Signals), and M for the ephemeral runner fleet. 

## Known issues
The configuration is kept in the state that was evaluated. These problems are known and not fixed:
- Runner names come from the MAC address that VMware derives from the clone path. Reusing a clone path reuses the name, and Loki merges the runs (M5).
- Alert delivery goes through a GitLab endpoint, so no notification arrives while GitLab itself is down (W0).
- Node Exporter dashboard: the two OOM panels are labeled "[Error]". Like the thesis, Gregg's Linux checklist counts OOM kills as saturation.
- One shared password for the `packer` build user is baked into every image.
- Runners are registered with an admin personal access token (`api` scope).
## License
 
MIT, see [`LICENSE`](LICENSE).
