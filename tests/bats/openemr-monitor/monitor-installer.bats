setup() {
    cd "${BATS_TEST_TMPDIR}" || return 1
    cp -R "${BATS_TEST_DIRNAME}/../../../utilities/openemr-monitor" "local templates"
    ln -s "local templates/monitor-installer" installer
    mkdir bin
    printf '#!/bin/sh\nexit 0\n' > bin/docker
    printf '#!/bin/sh\ntouch curl-called\nexit 1\n' > bin/curl
    chmod +x bin/docker bin/curl
    export PATH="${PWD}/bin:${PATH}"
}

install_monitor() {
    run bash ./installer "$1" 192.0.2.1 smtp.example.org:587 from@example.org dummy to@example.org
}

@test "install from a symlink uses the adjacent templates offline and preserves the originals" {
    echo '# local edit' >> "local templates/prometheus/prometheus.yml"
    install_monitor "new install"
    [[ ${status} -eq 0 ]]
    [[ ! -e curl-called ]]
    grep -Fq '# local edit' "new install/prometheus/prometheus.yml"
    grep -Fq '192.0.2.1' "new install/prometheus/prometheus.yml"
    grep -Fq 'hostIp' "local templates/prometheus/prometheus.yml"
    grep -Fq '192.0.2.1' "new install/grafana/provisioning/datasources/datasource.yml"
    grep -Fq 'to@example.org' "new install/alertmanager.yml"
    for file in docker-compose.yml prometheus/alert-rules.yml grafana/provisioning/dashboards/{dashboard.yml,dashboard-193.json}; do
        cmp "local templates/${file}" "new install/${file}"
    done
}

@test "a missing template fails before overwriting an existing installation" {
    rm "local templates/grafana/provisioning/datasources/datasource.yml"
    mkdir existing
    echo original > existing/alertmanager.yml
    install_monitor existing
    [[ ${status} -ne 0 ]]
    [[ ${output} == *datasource.yml* ]]
    grep -Fxq original existing/alertmanager.yml
}

@test "installing in the template directory cannot modify the checkout" {
    install_monitor "local templates"
    [[ ${status} -ne 0 ]]
    grep -Fq 'senderLoginPassword' "local templates/alertmanager.yml"
}
