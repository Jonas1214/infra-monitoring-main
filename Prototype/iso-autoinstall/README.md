# iso-autoinstall

This is an example how to configure autoinstall with Packer. The golden images
are provided by IS. Source code can be found at
<https://grumpy.omicron.at/itops/is/infrastructure-services/hashicorp_packer_lnx_base>

<https://github.com/goffinet/packer-kvm>

```bash
packer build -var-file=./pkrvars/ubuntu/workstation-amd64.pkrvars.hcl -force .
```
