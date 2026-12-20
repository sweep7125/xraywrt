profile-schema 1
profile Full
set mode core
mode core
mode-source user
sniff 0
observe-balancer auto
set core_log_level debug
server-host node.example.com
rules-target proxy
rules-target auto
direct-domains 0
provider-fake-domains 0
fake-domains 0
fake-enabled 0
geodata-cron 0 4 * * *
geodata geosite.dat https://geo.example.com/geosite.dat
geodata-ref geoip.dat
balancer-choice 0
