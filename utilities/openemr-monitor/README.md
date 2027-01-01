# OpenEMR Monitor Documentation

## Overview

OpenEMR Monitor is based on [Prometheus](https://prometheus.io/), [cAdvisor](https://github.com/google/cadvisor), [Grafana](https://grafana.com/), and [alertmanger](https://prometheus.io/docs/alerting/latest/alertmanager/) which helps administrator to monitor the status of containers.

## Implementation

Clone the repository to get the installer and its configuration templates together.

```sh
git clone https://github.com/openemr/openemr-devops.git
cd openemr-devops/utilities/openemr-monitor
```

### Install from local templates

Run the installer with a separate destination directory. It copies the templates
from this checkout, including local edits, and configures the copies. Downloading
the script alone is no longer supported. Back up any existing configuration in
the destination before rerunning the installer, which overwrites all seven files.

Start Docker and set the variables below first. Include the port in
`SMTP_SERVER` (for example, `smtp.example.org:587`). Run the installer in a
private terminal because it prints the SMTP settings, including the password.

```sh
bash monitor-installer "$HOME/openemr-monitor" "$HOST_IP" "$SMTP_SERVER" "$SENDER_EMAIL" "$SMTP_PASSWORD" "$RECEIVER_EMAIL"
```

Start Docker Compose in the destination directory.

### Manual setup

1. Modify the ip in [prometheus/prometheus.yml](https://github.com/openemr/openemr-devops/tree/master/utilities/openemr-monitor/prometheus/prometheus.yml) file and [grafana/provisioning/datasources/datasource.yml](https://github.com/openemr/openemr-devops/tree/master/utilities//openemr-monitor/grafana/provisioning/datasources/datasource.yml).

2. Modify the alert mail information in [alertmanager.yml](https://github.com/openemr/openemr-devops/tree/master/utilities/openemr-monitor/alertmanager.yml) file, or set the other alert methods.

3. Run `docker-compose up` from your command line until the log stop.
    - If you haven't already, [install Docker](https://docs.docker.com/install/) and [install compose](https://docs.docker.com/compose/install/) for your system.
	- If the firewall is enabled in your host, please make sure 3000, 3001, 3002, 3003 ports open.

### Web UI

 * Grafana: `http//<ip>:3000` and login with user `admin` password `admin`, and it import `ID 193` dashboard in [grafana/provisioning/datasources/dashboards](https://github.com/openemr/openemr-devops/tree/master/utilities//openemr-monitor/grafana/provisioning/dashboards)  by default.
 * Prometheus: `http//<ip>:3001`
 * cAdvisor: `http//<ip>:3002/metrics`
 * AlertManager `http//<ip>:3003` and define the rules in [prometheus/alert-rules.yml](https://github.com/openemr/openemr-devops/tree/master/utilities/openemr-monitor/prometheus/alert-rules.yml)
