#!/bin/bash
exec multipass exec worker1 -- bash -c "exec socat STDIO TCP:$1:$2"
