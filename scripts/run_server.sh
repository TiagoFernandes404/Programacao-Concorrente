#!/bin/bash
# Compila e arranca o servidor Erlang
cd "$(dirname "$0")/../server"
echo "A compilar módulos Erlang..."
erlc login_manager.erl game_manager.erl game_loop.erl server.erl
echo "A arrancar servidor na porta 5550..."
erl -s server start
