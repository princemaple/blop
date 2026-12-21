defmodule Blop.Socket do
  @moduledoc """
  A socket module that abstracts away the type of the connection it has with a server.
  """

  @doc false
  def connect(socket_module, host, port, opts, timeout \\ :infinity) do
    if exported?(socket_module, :connect, 4) do
      socket_module.connect(host, port, opts, timeout)
    else
      socket_module.connect(host, port, opts)
    end
  end

  @doc false
  def setopts({socket_module, conn}, opts) do
    socket_module.setopts(conn, opts)
  end

  @doc false
  def send({socket_module, conn}, msg) do
    socket_module.send(conn, msg)
  end

  @doc false
  def recv({socket_module, conn}, timeout \\ :infinity) do
    if exported?(socket_module, :recv, 3) do
      socket_module.recv(conn, 0, timeout)
    else
      socket_module.recv(conn, 0)
    end
  end

  @doc false
  def close({socket_module, conn}) do
    if exported?(socket_module, :close, 1) do
      socket_module.close(conn)
    else
      :ok
    end
  end

  defp exported?(module, function, arity) do
    Code.ensure_loaded?(module) and function_exported?(module, function, arity)
  end
end
