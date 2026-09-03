#!/bin/bash

touch /etc/resolv.conf

echo "nameserver 8.8.8.8" | tee /etc/resolv.conf
