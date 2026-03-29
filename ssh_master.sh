#!/bin/bash
exec multipass exec master -- bash -c "exec socat STDIO TCP:$1:$2"
