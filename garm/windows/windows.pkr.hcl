# The Windows Server 2025 image GARM's `windows` scale set boots: the latest patched marketplace image plus the tools in
# provision.ps1, published as a new version of a gallery image definition. See ../README.md#windows for the one-time
# Azure setup and the scale set.
#
#   packer init garm/windows && packer build -var image_version=2026.12.1 garm/windows
#
# The windows-image workflow runs this monthly, signed in to Azure with GitHub's OIDC token (no stored secret).

packer {
  required_plugins {
    azure = {
      source  = "github.com/hashicorp/azure"
      version = "~> 2"
    }
  }
}

variable "subscription_id" {
  type    = string
  default = env("AZURE_SUBSCRIPTION_ID")
}

variable "tenant_id" {
  type    = string
  default = env("AZURE_TENANT_ID")
}

variable "client_id" {
  type    = string
  default = env("AZURE_CLIENT_ID")
}

# Set inside a GitHub Actions job with `id-token: write`; empty elsewhere, where Packer falls back to `az login`.
variable "oidc_request_url" {
  type    = string
  default = env("ACTIONS_ID_TOKEN_REQUEST_URL")
}

variable "oidc_request_token" {
  type      = string
  default   = env("ACTIONS_ID_TOKEN_REQUEST_TOKEN")
  sensitive = true
}

# Holds the gallery, and Packer's temporary build VM, key vault and network, so the build identity needs no rights
# outside it.
variable "resource_group" {
  type    = string
  default = "rg-runner-images"
}

variable "gallery" {
  type    = string
  default = "vizmo_runners"
}

variable "image_name" {
  type    = string
  default = "windows-2025-runner"
}

# Gallery versions are MAJOR.MINOR.PATCH; the workflow uses year, month and one above the month's highest version, for example 2026.12.4.
variable "image_version" {
  type = string
}

variable "location" {
  type    = string
  default = "newzealandnorth"
}

source "azure-arm" "windows" {
  subscription_id    = var.subscription_id
  tenant_id          = var.tenant_id
  client_id          = var.client_id
  oidc_request_url   = var.oidc_request_url
  oidc_request_token = var.oidc_request_token
  use_azure_cli_auth = var.oidc_request_url == ""

  build_resource_group_name = var.resource_group
  # A SCSI size for the build: the image definition declares both disk controllers, so the NVMe-only v6 sizes the
  # scale set uses can still boot it. The build VM is regular-priced, and Dasv4 is a family the subscription has
  # regular-core quota for in newzealandnorth (Dasv5 has none).
  vm_size         = "Standard_D8as_v4"
  os_type         = "Windows"
  image_publisher = "MicrosoftWindowsServer"
  image_offer     = "WindowsServer"
  image_sku       = "2025-datacenter-g2"
  image_version   = "latest"
  os_disk_size_gb = 128

  communicator   = "winrm"
  winrm_use_ssl  = true
  winrm_insecure = true
  winrm_timeout  = "15m"
  winrm_username = "packer"

  shared_image_gallery_destination {
    subscription   = var.subscription_id
    resource_group = var.resource_group
    gallery_name   = var.gallery
    image_name     = var.image_name
    image_version  = var.image_version
    target_region {
      name = var.location
    }
  }

  azure_tags = {
    purpose = "github-runner-image"
  }
}

build {
  sources = ["source.azure-arm.windows"]

  provisioner "powershell" {
    script = "${path.root}/provision.ps1"
  }

  # Visual Studio Build Tools and the long-path setting take effect after a restart.
  provisioner "windows-restart" {
    restart_timeout = "30m"
  }

  provisioner "powershell" {
    script = "${path.root}/verify.ps1"
  }

  # Generalise for capture (Azure's documented sequence: wait for the guest agent, sysprep, wait for the reseal state).
  provisioner "powershell" {
    inline = [
      "while ((Get-Service RdAgent).Status -ne 'Running') { Start-Sleep -s 5 }",
      "while ((Get-Service WindowsAzureGuestAgent).Status -ne 'Running') { Start-Sleep -s 5 }",
      "& $env:SystemRoot\\System32\\Sysprep\\Sysprep.exe /oobe /generalize /quiet /quit /mode:vm",
      "while ($true) { $state = Get-ItemProperty HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Setup\\State | Select-Object ImageState; if ($state.ImageState -ne 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE') { Write-Output $state.ImageState; Start-Sleep -s 10 } else { break } }",
    ]
  }
}
