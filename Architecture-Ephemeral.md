# Prototype Architecture

This architecture diagram illustrates the integration of GitLab with a monitoring stack consisting of Prometheus, Loki, Grafana, and Alertmanager. The setup is distributed across four static virtual machines (VMs) plus a dynamically scaled fleet of ephemeral GitLab Runner VMs. It shows how the VMs are organized, how the components interact, and how ephemeral runners self-register with the monitoring stack at boot via `file_sd_configs`.
 
```mermaid
graph LR
    subgraph VM1["VM 1 · GitLab Server"]
        direction TB
        gitlab["GitLab"]
        ne1["Node Exporter"]
        pt1["Promtail"]
    end

    subgraph VM2["VM 2 · GitLab Runner (static)"]
        direction TB
        runner["GitLab Runner"]
        ne2["Node Exporter"] 
        pt2["Promtail"]
    end

    subgraph VM3["VM 3 · Application Host"]
        direction TB
        app["siege / stress-ng"]
        ne3["Node Exporter"]
        pt3["Promtail"]
    end

    subgraph fleet["Ephemeral Runner Fleet (N clones)"]
        direction TB
        golden["Golden Image\n(Packer + Ansible)"]
        eph["Ephemeral Runner VM"]
        neE["Node Exporter"]
        ptE["Promtail"]
        golden -.->|vmrun clone| eph
    end

    mhub(["metrics"])
    lhub(["logs"])

    ne1 & ne2 & ne3 --> mhub
    neE -.-> mhub
    mhub --> prom
    linkStyle 1,2,3,5 stroke:#f0a30a,stroke-width:2px
    linkStyle 4 stroke:#f0a30a,stroke-width:2px,stroke-dasharray:5 5

    pt1 & pt2 & pt3 & ptE --> lhub --> loki
    linkStyle 6,7,8,9,10 stroke:#7b68ee,stroke-width:2px

    subgraph VM4["VM 4 · Monitoring Stack"]
        direction TB
        prom["Prometheus"]
        loki["Loki"]
        grafana["Grafana"]
        alert["Alertmanager"]
        prom --> grafana
        loki --> grafana
        prom --> alert
    end

    eph -.->|"register / deregister\n(SSH → file_sd)"| prom

    gitlab -->|triggers| runner
    gitlab -->|triggers| eph

    classDef exporterStyle fill:#f0a30a,stroke:#b87800,color:#000
    classDef promtailStyle fill:#7b68ee,stroke:#5a4db5,color:#fff
    classDef monitoringStyle fill:#2ecc71,stroke:#1a8a4a,color:#fff
    classDef hubStyle fill:#ddd,stroke:#999,color:#333
    classDef ephemeralStyle fill:#e8d5f5,stroke:#9b59b6,color:#000,stroke-dasharray:5 5

    class ne1,ne2,ne3,neE exporterStyle
    class pt1,pt2,pt3,ptE promtailStyle
    class prom,loki,grafana,alert monitoringStyle
    class mhub,lhub hubStyle
    class fleet ephemeralStyle
```