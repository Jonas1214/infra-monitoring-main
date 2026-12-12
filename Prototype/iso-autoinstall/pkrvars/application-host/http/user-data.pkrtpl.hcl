#cloud-config
autoinstall:
    version: 1
    # early-commands:
      # workaround to stop ssh for packer as it thinks it timed out
    #   - sudo systemctl stop ssh
    # apt:
    #     geoip: false
    #     preserve_sources_list: false
    #     primary:
    #       - arches: [ default ]
    #         uri: http://apt.omicron.at/ubuntu/archive.ubuntu.com/ubuntu
    #     security:
    #       - arches: [ default ]
    #         uri: http://apt.omicron.at/ubuntu/security.ubuntu.com/ubuntu
    timezone: Europe/Vienna
    locale: en_US
    keyboard:
        layout: de
        variant: ""
    # write_files:
    #   - path: /etc/systemd/timesyncd.conf
    #     content: |
    #       [Time]
    #       NTP=time.omicron.at
    #       RootDistanceMaxSec=5
    #       PollIntervalMinSec=32
    #       PollIntervalMaxSec=2048
    #     owner: root:root
    #     permissions: '0644'
    # network:
    #     network:
    #         version: 2
    #         ethernets:
    #             ens192:
    #                 dhcp4: true
    #                 #nameservers:
    #                 #addresses: [172.22.100.109, 172.22.100.15]
    #                 #search: [omicron.at]
    package_upgrade: true
    packages: [ open-vm-tools, net-tools, software-properties-common, apt-transport-https, ca-certificates, lsb-release, cloud-init, debsums, libpam-tmpdir ]
    identity:
        hostname: application-host
        username: ${username}
        realname: Packer Automation User
        password: ${password}
    ssh:
        install-server: yes
        allow-pw: yes
        authorized-keys: [ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKBHnbyzk9zK9xE4p6VaQEi0CWPBz/RqATDYHAbJe0+C]
    storage:
        # layout:
        #     name: lvm
        #     sizing-policy: all
      # disks
      config:
        - id: largest-disk
          match:
              size: largest
          ptable: gpt
          type: disk
          preserve: false
          wipe: superblock-recursive
        # partitions
        - id: partition-boot-efi
          device: largest-disk
          size: 1G
          number: 1
          preserve: false
          grub_device: true
          type: partition
        - id: partition-boot
          device: largest-disk
          size: 2G
          number: 2
          preserve: false
          type: partition
        - id: partition-lvm_volgroup
          device: largest-disk
          size: -1
          wipe: superblock
          number: 3
          preserve: false
          type: partition
        # formats + mounts partitions
        - id: format-boot-efi
          fstype: fat32
          volume: partition-boot-efi
          preserve: false
          type: format
        - id: mount-boot-efi
          path: /boot/efi
          device: format-boot-efi
          type: mount
        - id: format-boot
          fstype: ext4
          volume: partition-boot
          preserve: false
          type: format
        - id: mount-boot
          path: /boot
          device: format-boot
          type: mount
        # lvm volgroup
        - id: lvm_volgroup-0
          name: ubuntu-vg
          devices:
              - partition-lvm_volgroup
          preserve: false
          id: lvm_volgroup-0
          type: lvm_volgroup
        # lvm lv root
        - id: lvm_lv-root
          name: root-lv
          volgroup: lvm_volgroup-0
          size: 20%
          preserve: false
          path: /dev/ubuntu-vg/root-lv
          type: lvm_partition
        - id: format-lvm_lv-root
          fstype: ext4
          volume: lvm_lv-root
          preserve: false
          type: format
        - id: mount-lvm_lv-root
          path: /
          device: format-lvm_lv-root
          type: mount
        # lvm lv home
        - id: lvm_lv-home
          name: home-lv
          volgroup: lvm_volgroup-0
          size: 5%
          preserve: false
          path: /dev/ubuntu-vg/home-lv
          type: lvm_partition
        - id: format-lvm_lv-home
          fstype: ext4
          volume: lvm_lv-home
          preserve: false
          type: format
        - id: mount-lvm_lv-home
          path: /home
          device: format-lvm_lv-home
          type: mount
        # lvm lv var
        - id: lvm_lv-var
          name: var-lv
          volgroup: lvm_volgroup-0
          size: 30%
          preserve: false
          path: /dev/ubuntu-vg/var-lv
          type: lvm_partition
        - id: format-lvm_lv-var
          fstype: ext4
          volume: lvm_lv-var
          preserve: false
          type: format
        - id: mount-lvm_lv-var
          path: /var
          device: format-lvm_lv-var
          type: mount
        # lvm lv var log
        - id: lvm_lv-var-log
          name: var-log-lv
          volgroup: lvm_volgroup-0
          size: 10%
          preserve: false
          path: /dev/ubuntu-vg/var-log-lv
          type: lvm_partition
        - id: format-lvm_lv-var-log
          fstype: ext4
          volume: lvm_lv-var-log
          preserve: false
          type: format
        - id: mount-lvm_lv-var-log
          path: /var/log
          device: format-lvm_lv-var-log
          type: mount
        # lvm lv var log audit
        - id: lvm_lv-var-log-audit
          name: var-log-audit-lv
          volgroup: lvm_volgroup-0
          size: 5%
          preserve: false
          path: /dev/ubuntu-vg/var-log-audit-lv
          type: lvm_partition
        - id: format-lvm_lv-var-log-audit
          fstype: ext4
          volume: lvm_lv-var-log-audit
          preserve: false
          type: format
        - id: mount-lvm_lv-var-log-audit
          path: /var/log/audit
          device: format-lvm_lv-var-log-audit
          type: mount
        # lvm lv tmp
        - id: lvm_lv-tmp
          name: tmp-lv
          volgroup: lvm_volgroup-0
          size: 5%
          preserve: false
          path: /dev/ubuntu-vg/tmp-lv
          type: lvm_partition
        - id: format-lvm_lv-tmp
          fstype: ext4
          volume: lvm_lv-tmp
          preserve: false
          type: format
        - id: mount-lvm_lv-tmp
          path: /tmp
          device: format-lvm_lv-tmp
          type: mount
        # # lvm lv var tmp
        # - id: lvm_lv-var-tmp
        #   name: var-tmp-lv
        #   volgroup: lvm_volgroup-0
        #   size: 5%
        #   preserve: false
        #   path: /dev/ubuntu-vg/var-tmp-lv
        #   type: lvm_partition
        # - id: format-lvm_lv-var-tmp
        #   fstype: ext4
        #   volume: lvm_lv-var-tmp
        #   preserve: false
        #   type: format
        # - id: mount-lvm_lv-var-tmp
        #   path: /var/tmp
        #   device: format-lvm_lv-var-tmp
        #   type: mount
        # lvm lv workload
        - id: lvm_lv-workload
          name: workload-lv
          volgroup: lvm_volgroup-0
          size: 20%
          preserve: false
          path: /dev/ubuntu-vg/workload-lv
          type: lvm_partition
        - id: format-lvm_lv-workload
          fstype: xfs
          volume: lvm_lv-workload
          preserve: false
          type: format
        - id: mount-lvm_lv-workload
          path: /workload
          device: format-lvm_lv-workload
          type: mount

    user-data:
        disable_root: false
    late-commands:
      - wget http://certdata.omicron.at/OMICRONelectronicsRootCA.crt -O /target/usr/local/share/ca-certificates/OMICRONelectronicsRootCA.crt
      - wget http://certdata.omicron.at/OMICRONelectronicsInfrastructureCA.crt -O /target/usr/local/share/ca-certificates/OMICRONelectronicsInfrastructureCA.crt
      - wget http://certdata.omicron.at/OMICRONelectronicsIdentityCA.crt -O /target/usr/local/share/ca-certificates/OMICRONelectronicsIdentityCA.crt
      - curtin in-target -- update-ca-certificates

      - echo '${username} ALL=(ALL:ALL) ALL' > /target/etc/sudoers.d/${username}
      - curtin in-target -- chmod 440 /etc/sudoers.d/${username}
