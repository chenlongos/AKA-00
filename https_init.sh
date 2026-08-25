#!/bin/sh

KEY_PEM="/home/cat/AKA-00/key.pem"
CERT_PEM="/home/cat/AKA-00/cert.pem"

if ! ( [ -f "$KEY_PEM" ] && [ -f "$CERT_PEM" ] ) ; then
  openssl req -x509 -newkey rsa:4096 -keyout "$KEY_PEM" -out "$CERT_PEM" -days 3650 -nodes -subj "/C=CN/ST=Beijing/L=Beijing/O=MyOrg/OU=MyDept/CN=localhost"
fi
