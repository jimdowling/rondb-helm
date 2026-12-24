{{/*
lakeSync's configuration file. Secrets are not in it: it names the files that
the credential Secrets are mounted as. Numbers go through int64, since Helm
reads YAML numbers as floats and would print 1000000 as 1e+06.
*/}}
{{- define "rondb.lakesync.config" -}}
{{- $l := .Values.lakesync -}}
{{- $catalog := dict "type" $l.catalog.type "auth" $l.catalog.auth -}}
{{- range $key := list "uri" "warehouse" "tokenUri" "scope" "signingRegion" "signingName" -}}
{{- with (index $l.catalog $key) -}}
{{- $_ := set $catalog $key . -}}
{{- end -}}
{{- end -}}
{{- if $l.catalog.properties -}}
{{- $_ := set $catalog "properties" $l.catalog.properties -}}
{{- end -}}
{{- if eq $l.catalog.auth "oauth2" -}}
{{- $_ := set $catalog "clientIdFile" "/etc/lakesync/catalog/client-id" -}}
{{- $_ := set $catalog "clientSecretFile" "/etc/lakesync/catalog/client-secret" -}}
{{- else if eq $l.catalog.auth "bearer" -}}
{{- $_ := set $catalog "tokenFile" "/etc/lakesync/catalog/token" -}}
{{- else if eq $l.catalog.auth "basic" -}}
{{- $_ := set $catalog "usernameFile" "/etc/lakesync/catalog/username" -}}
{{- $_ := set $catalog "passwordFile" "/etc/lakesync/catalog/password" -}}
{{- end -}}
{{- $s3 := dict "pathStyleAccess" $l.s3.pathStyleAccess -}}
{{- range $key := list "endpoint" "region" -}}
{{- with (index $l.s3 $key) -}}
{{- $_ := set $s3 $key . -}}
{{- end -}}
{{- end -}}
{{- if $l.s3.credentialsSecretName -}}
{{- $_ := set $s3 "accessKeyFile" "/etc/lakesync/s3/access-key" -}}
{{- $_ := set $s3 "secretKeyFile" "/etc/lakesync/s3/secret-key" -}}
{{- /* Read only if the Secret has the key: static keys come without a token. */ -}}
{{- $_ := set $s3 "sessionTokenFile" "/etc/lakesync/s3/session-token" -}}
{{- end -}}
{{- $peers := list -}}
{{- range $i := until (int $l.replicas) -}}
{{- $id := printf "%s-%d" $.Values.meta.lakesync.statefulSetName $i -}}
{{- $url := printf "http://%s.%s.%s.svc.cluster.local:%d" $id $.Values.meta.lakesync.headlessClusterIpName $.Release.Namespace (int $l.port) -}}
{{- $peers = append $peers (dict "id" $id "url" $url) -}}
{{- end -}}
{{- $election := dict
    "enabled" (gt (int $l.replicas) 1)
    "leaseName" $.Values.meta.lakesync.statefulSetName
    "namespace" $.Release.Namespace
-}}
{{- $rondb := dict
    "connectString" (printf "%s:%d" (include "rondb.mgmdHostname" $) (int .Values.meta.mgmd.headlessClusterIp.port))
    "eventBufferMaxBytes" (int64 $l.buffer.eventBufferMaxBytes)
-}}
{{- with $l.witnessTable -}}
{{- $_ := set $rondb "witnessTable" . -}}
{{- end -}}
{{- $config := dict
    "logLevel" $l.logLevel
    "replicas" (dict "peers" $peers "leaderElection" $election)
    "rondb" $rondb
    "buffer" (dict
        "dir" "/var/lib/lakesync"
        "segmentBytes" (int64 $l.buffer.segmentBytes)
        "fsyncIntervalMs" (int64 $l.buffer.fsyncIntervalMs))
    "sync" (dict
        "maxIntervalSeconds" (int64 $l.sync.maxIntervalSeconds)
        "maxBatchRows" (int64 $l.sync.maxBatchRows)
        "maxBatchBytes" (int64 $l.sync.maxBatchBytes)
        "idleCheckpointSeconds" (int64 $l.sync.idleCheckpointSeconds)
        "idleCheckpointLogBytes" (int64 $l.sync.idleCheckpointLogBytes)
        "durabilityLagGcis" (int64 $l.sync.durabilityLagGcis))
    "commit" (dict "orphanGraceSeconds" (int64 $l.commit.orphanGraceSeconds))
    "writer" (dict
        "targetFileBytes" (int64 $l.writer.targetFileBytes)
        "compression" $l.writer.compression
        "maxRowGroupRows" (int64 $l.writer.maxRowGroupRows))
    "catalog" $catalog
    "s3" $s3
    "http" (dict "port" (int64 $l.port))
    "tables" $l.tables
-}}
{{ $config | toPrettyJson }}
{{- end -}}
