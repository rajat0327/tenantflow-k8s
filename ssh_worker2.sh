#!/bin/bash
exec multipass exec worker2 -- bash -c "exec socat STDIO TCP:$1:$2"
