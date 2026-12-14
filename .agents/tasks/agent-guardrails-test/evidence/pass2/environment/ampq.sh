#!/bin/zsh
unset AWS_PROFILE
WS=$(cat /tmp/ws)
Q=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))' "$1")
uvx --quiet awscurl --service aps --region us-west-2 "https://aps-workspaces.us-west-2.amazonaws.com/workspaces/$WS/api/v1/query?query=$Q" 2>&1
