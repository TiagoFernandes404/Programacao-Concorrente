#!/bin/bash
# Compila e arranca o cliente Java
cd "$(dirname "$0")/../client"
echo "A compilar GameClient..."
javac -cp lib/core.jar GameClient.java
echo "A arrancar cliente..."
java -cp .:lib/core.jar GameClient
