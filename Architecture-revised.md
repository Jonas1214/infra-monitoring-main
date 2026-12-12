```mermaid
---
config:
  layout: elk
  elk:
    mergeEdges: false
    nodePlacementStrategy: NETWORK_SIMPLEX
  themeVariables:
    fontSize: 48px
  themeCSS: ".edgeLabel, .edgeLabel p, .edgeLabel span, .labelBkg { background-color: #FFFFFF !important; } .edgeLabel rect { opacity: 1 !important; fill: #FFFFFF !important; }"
  flowchart:
    nodeSpacing: 24
    rankSpacing: 36
    padding: 12
    wrappingWidth: 2000
---
flowchart TB

    subgraph VM1[" "]
        h_VM1["<b>VM1&nbsp;·&nbsp;gitlab-server</b>"]
        gitlab["GitLab&nbsp;CE<br/><i>alert&nbsp;integration</i>"]
        m80["/-/metrics&nbsp;:80"]
        we["Web&nbsp;Exporter&nbsp;:8083"]
        ag1["NE · PT"]
    end

    subgraph VM3[" "]
        h_VM3["<b>VM3&nbsp;·&nbsp;application-host</b>"]
        app["demo-app&nbsp;repo"]
        ag3["NE · PT"]
    end

    subgraph VM2[" "]
        h_VM2["<b>VM2&nbsp;·&nbsp;gitlab-runner</b>"]
        runner["Runner<br/>(persistent)"]
        ag2["NE · PT"]
    end

    subgraph FLEET[" "]
        h_FLEET["<b>Ephemeral&nbsp;fleet&nbsp;·&nbsp;0…N</b>"]
        golden["Golden&nbsp;image"]
        subgraph CLONE[" "]
            h_CLONE["<b>ephemeral-#lt;mac#gt;</b>"]
            fb["first-boot&nbsp;/<br/>shutdown&nbsp;hook"]
            rmE["Runner&nbsp;:9252"]
            agE["NE&nbsp;·&nbsp;PT&nbsp;+&nbsp;journal"]
        end
    end

    legend["<div style='text-align:left'><b>Legend</b><br/>NE&nbsp;=&nbsp;Node&nbsp;Exporter&nbsp;(:9100)<br/>PT&nbsp;=&nbsp;Promtail&nbsp;log&nbsp;agent<br/><span style='color:#D9730D'>━━</span>&nbsp;metrics&nbsp;(pull)<br/><span style='color:#6A4BC4'>╍╍</span>&nbsp;logs&nbsp;(push)<br/><span style='color:#C0392B'>━━</span>&nbsp;alerting<br/><span style='color:#B07D00'>━━</span>&nbsp;dashboard&nbsp;queries<br/><span style='color:#444'>━━</span>&nbsp;CI&nbsp;/&nbsp;registration<br/><span style='color:#444'>┈┈</span>&nbsp;image&nbsp;clone&nbsp;(hypervisor)<br/>Rounded&nbsp;nodes:&nbsp;merge&nbsp;points&nbsp;only<br/>Arrowheads:&nbsp;direction&nbsp;of&nbsp;data&nbsp;flow</div>"]

    mhub(["metrics&nbsp;·&nbsp;pull&nbsp;15&nbsp;s"])
    lhub(["logs&nbsp;·&nbsp;push"])

    subgraph VM4[" "]
        h_VM4["<b>VM4&nbsp;·&nbsp;monitoring-host</b>"]
        lc["runner-lifecycle.sh"]
        ag4["NE · PT"]
        subgraph DC[" "]
            h_DC["<b>Docker&nbsp;Compose</b>"]
            prom["Prometheus&nbsp;:9090"]
            loki["Loki&nbsp;:3100"]
            am["Alertmanager&nbsp;:9093"]
            graf["Grafana&nbsp;:3000"]
        end
    end

    gitlab <-->|"poll&nbsp;jobs"| runner
    gitlab <-->|"poll&nbsp;jobs"| rmE
    gitlab <-->|"git&nbsp;push"| app
    golden -. "vmrun&nbsp;clone" .-> CLONE

    m80 --- mhub
    we --- mhub
    ag1 --- mhub
    ag3 --- mhub
    ag2 --- mhub
    rmE --- mhub
    agE --- mhub
    mhub --- ag4
    mhub --> prom

    ag1 --- lhub
    ag3 --- lhub
    ag2 --- lhub
    agE --- lhub
    lhub --- ag4
    lhub --> loki

    fb -- "SSH:&nbsp;(de)register" --> lc
    lc -- "file_sd" --> prom

    prom -- "alerts" --> am
    gitlab <-->|"webhook"| am

    prom -- "PromQL" --> graf
    loki -- "LogQL" --> graf

    gitlab <-->|"(un)register"| fb

    %% invisible links: put each box title in its own row above the box content (keep these last)
    h_VM1 ~~~ gitlab
    h_VM3 ~~~ app
    h_VM2 ~~~ runner
    h_FLEET ~~~ golden
    h_CLONE ~~~ fb
    h_VM4 ~~~ lc
    h_DC ~~~ prom
    lhub ~~~ legend

    linkStyle 0,1 stroke:#444,stroke-width:3.5px
    linkStyle 2,25 stroke:#444,stroke-width:3.5px,marker-end:none
    linkStyle 3 stroke:#444,stroke-width:3.5px,stroke-dasharray:2 4
    linkStyle 4,5,6,7,8,9,10,11,12 stroke:#D9730D,stroke-width:4.5px
    linkStyle 13,14,15,16,17,18 stroke:#6A4BC4,stroke-width:4.5px,stroke-dasharray:10 6
    linkStyle 19,20 stroke:#444,stroke-width:3.5px
    linkStyle 21 stroke:#C0392B,stroke-width:4.5px
    linkStyle 22 stroke:#C0392B,stroke-width:4.5px,marker-end:none
    linkStyle 23,24 stroke:#B07D00,stroke-width:3.5px

    classDef hdr fill:none,stroke:none,color:#333,font-weight:bold
    classDef legendStyle fill:#FFFFFF,stroke:#999,stroke-width:2px
    classDef gitlabStyle fill:#DCEBFA,stroke:#2E6DB4,stroke-width:3.5px,color:#0B2545
    classDef runnerStyle fill:#D5F2EE,stroke:#1B8A7A,stroke-width:3.5px,color:#06332D
    classDef appStyle fill:#E9F2DA,stroke:#5E8C31,stroke-width:3.5px,color:#1E3A0A
    classDef neStyle fill:#FBE3CC,stroke:#D9730D,stroke-width:3.5px,color:#4A2600
    classDef agentStyle fill:#FFFFFF,stroke:#7A6A9E,stroke-width:3.5px,color:#2A2340
    classDef lokiStyle fill:#E6DFF7,stroke:#6A4BC4,stroke-width:3.5px,color:#22155A
    classDef promStyle fill:#F8D7D3,stroke:#C0392B,stroke-width:3.5px,color:#4A0F09
    classDef grafStyle fill:#FFF0C2,stroke:#B07D00,stroke-width:3.5px,color:#3D2B00
    classDef scriptStyle fill:#ECEFF3,stroke:#5A6B7D,stroke-width:3.5px,color:#1C2630
    classDef hubMetrics fill:#FFFFFF,stroke:#D9730D,stroke-width:5px,color:#4A2600
    classDef hubLogs fill:#FFFFFF,stroke:#6A4BC4,stroke-width:5px,color:#22155A

    class h_VM1,h_VM3,h_VM2,h_FLEET,h_CLONE,h_VM4,h_DC hdr
    class legend legendStyle
    class gitlab gitlabStyle
    class runner,golden,rmE runnerStyle
    class app appStyle
    class m80,we neStyle
    class ag1,ag2,ag3,agE,ag4 agentStyle
    class loki lokiStyle
    class prom,am promStyle
    class graf grafStyle
    class lc,fb scriptStyle
    class mhub hubMetrics
    class lhub hubLogs

    style VM1 fill:#F4F8FD,stroke:#2E6DB4,stroke-width:2.5px
    style VM2 fill:#F2FAF8,stroke:#1B8A7A,stroke-width:2.5px
    style VM3 fill:#F6FAF0,stroke:#5E8C31,stroke-width:2.5px
    style FLEET fill:#F2FAF8,stroke:#1B8A7A,stroke-width:2.5px,stroke-dasharray:6 4
    style CLONE fill:#FFFFFF,stroke:#1B8A7A,stroke-width:2px,stroke-dasharray:4 4
    style VM4 fill:#F6F6F6,stroke:#555,stroke-width:2.5px
    style DC fill:#FFFFFF,stroke:#888,stroke-width:2px,stroke-dasharray:4 3
```