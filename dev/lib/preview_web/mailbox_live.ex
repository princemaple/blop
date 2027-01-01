defmodule PreviewWeb.MailboxLive do
  use Phoenix.LiveView, log: false

  alias Preview.{FakeServer, Mail, Samples, Session}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Session.subscribe()

    {:ok,
     assign(socket,
       session: Session.info(),
       folder: "INBOX",
       top: nil,
       page: nil,
       selected: nil,
       message: nil,
       tab: "message",
       busy: nil,
       error: nil,
       composing?: false,
       log?: false
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    folder = params["folder"] || "INBOX"
    top = integer(params["top"])
    selected = integer(params["sequence"])
    assigns = socket.assigns
    list? = {folder, top} != {assigns.folder, assigns.top} or is_nil(assigns.page)
    open? = {folder, selected} != {assigns.folder, assigns.selected}

    socket = assign(socket, folder: folder, top: top, selected: selected)
    socket = if open?, do: open_message(socket), else: socket
    {:noreply, if(list?, do: load_list(socket), else: socket)}
  end

  defp integer(nil), do: nil

  defp integer(value) do
    case Integer.parse(value) do
      {number, ""} when number > 0 -> number
      _ -> nil
    end
  end

  defp load_list(%{assigns: %{session: %{account: nil}}} = socket), do: socket

  defp load_list(%{assigns: %{folder: folder, top: top}} = socket) do
    run(socket, :list, fn -> Mail.list(folder, top) end)
  end

  defp open_message(%{assigns: %{selected: nil}} = socket), do: assign(socket, message: nil)
  defp open_message(%{assigns: %{session: %{account: nil}}} = socket), do: socket

  defp open_message(%{assigns: %{folder: folder, selected: sequence}} = socket) do
    socket
    |> assign(message: nil, tab: "message", composing?: false)
    |> run(:open, fn -> Mail.open(folder, sequence) end)
  end

  # IMAP calls can take seconds, so they never run in this process. A newer call with the same
  # name replaces an older one.
  defp run(socket, name, fun) do
    if connected?(socket),
      do: socket |> assign(busy: name, error: nil) |> start_async(name, fun),
      else: socket
  end

  @impl true
  def handle_async(name, {:ok, result}, socket) do
    {:noreply, socket |> assign(busy: nil) |> done(name, result)}
  end

  def handle_async(_name, {:exit, reason}, socket) do
    {:noreply, assign(socket, busy: nil, error: describe(reason))}
  end

  defp done(socket, _name, {:error, reason}), do: assign(socket, error: describe(reason))
  defp done(socket, :list, {:ok, page}), do: assign(socket, page: page)
  defp done(socket, :open, {:ok, message}), do: assign(socket, message: message)

  defp done(socket, :connect, :ok) do
    socket |> assign(session: Session.info(), page: nil) |> push_patch(to: "/")
  end

  defp done(socket, :append, {:ok, _}), do: socket |> assign(composing?: false) |> load_list()
  defp done(socket, _name, _result), do: load_list(socket)

  defp describe({status, text}) when is_binary(status) and is_binary(text),
    do: "#{status} #{text}"

  defp describe(reason) when is_binary(reason), do: String.replace_invalid(reason)
  defp describe(reason), do: inspect(reason)

  @impl true
  def handle_info({:session, %{account: nil} = session}, socket) do
    {:noreply, assign(socket, session: session, page: nil, message: nil, composing?: false)}
  end

  def handle_info({:session, session}, socket) do
    connected? = is_nil(socket.assigns.session.account)
    socket = assign(socket, session: session)
    {:noreply, if(connected?, do: load_list(socket), else: socket)}
  end

  # message content is loaded outside of this process, so its errors only arrive here
  def handle_info({:lost, reason}, socket) do
    {:noreply, assign(socket, error: describe(reason))}
  end

  def handle_info({:updated, folder}, %{assigns: %{folder: folder}} = socket) do
    {:noreply, load_list(socket)}
  end

  def handle_info({:updated, _folder}, socket), do: {:noreply, socket}

  @impl true
  def handle_event("connect", params, socket) do
    account = %{
      host: String.trim(params["host"]),
      port: integer(params["port"]) || 993,
      tls: params["tls"] == "true",
      username: params["username"],
      password: params["password"]
    }

    {:noreply, run(socket, :connect, fn -> Session.connect(account) end)}
  end

  def handle_event("connect_fake", _, socket) do
    {:noreply, run(socket, :connect, fn -> Session.connect(FakeServer.account()) end)}
  end

  def handle_event("disconnect", _, socket) do
    {:noreply, run(socket, :disconnect, fn -> Session.disconnect() end)}
  end

  def handle_event("refresh", _, socket), do: {:noreply, load_list(socket)}

  def handle_event("watch", _, %{assigns: %{session: session, folder: folder}} = socket) do
    folder = if session.watching != folder, do: folder
    {:noreply, run(socket, :watch, fn -> Session.watch(folder) end)}
  end

  def handle_event("samples", _, socket) do
    {:noreply,
     run(socket, :samples, fn -> with(:ok <- Samples.load(), do: Session.refresh()) end)}
  end

  def handle_event("seen", %{"seen" => seen}, socket) do
    %{folder: folder, selected: sequence} = socket.assigns
    {:noreply, run(socket, :seen, fn -> Mail.mark_seen(folder, sequence, seen == "true") end)}
  end

  def handle_event("compose", _, socket) do
    {:noreply, update(socket, :composing?, &not/1)}
  end

  def handle_event("append", %{"to" => to, "subject" => subject, "text" => text}, socket) do
    folder = socket.assigns.folder
    {:noreply, run(socket, :append, fn -> Mail.append(folder, to, subject, text) end)}
  end

  def handle_event("tab", %{"tab" => tab}, socket), do: {:noreply, assign(socket, tab: tab)}
  def handle_event("log", _, socket), do: {:noreply, update(socket, :log?, &not/1)}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex h-dvh flex-col gap-3 p-3">
      <header class="flex flex-wrap items-center gap-2">
        <h1 class="mr-auto font-semibold">
          Blop preview
          <span :if={@session.account} class="font-normal text-slate-500">{@session.account}</span>
        </h1>
        <span :if={@busy} role="status" class="text-sm text-slate-500">Working…</span>
        <%= if @session.account do %>
          <.button :if={local?(@session.account)} phx-click="samples" disabled={@busy == :samples}>
            Add sample mail
          </.button>
          <.button phx-click="compose">Append a message</.button>
          <.button phx-click="watch" aria-pressed={to_string(@session.watching == @folder)}>
            {if @session.watching == @folder, do: "Stop IDLE", else: "Watch with IDLE"}
          </.button>
          <.button phx-click="refresh">Refresh</.button>
          <.button phx-click="disconnect">Disconnect</.button>
        <% end %>
      </header>

      <pre
        :if={@error}
        role="alert"
        class="max-h-40 shrink-0 overflow-auto whitespace-pre-wrap rounded-lg border border-red-200 bg-red-50 px-4 py-2 text-sm text-red-800"
      >{@error}</pre>

      <.connect_form :if={!@session.account} busy={@busy == :connect} />

      <main
        :if={@session.account}
        class="grid min-h-0 flex-1 gap-3 max-md:grid-rows-[auto_minmax(0,1fr)] md:grid-cols-[12rem_minmax(18rem,24rem)_minmax(0,1fr)]"
      >
        <.folders folders={@session.folders} current={@folder} />
        <.message_list
          page={@page}
          folder={@folder}
          top={@top}
          selected={@selected}
          hidden_on_phone={@selected != nil or @composing?}
        />
        <section
          aria-label="Message"
          class={[
            "flex min-h-0 min-w-0 flex-col overflow-hidden rounded-lg border border-slate-200 bg-white shadow-sm",
            !(@selected || @composing?) && "max-md:hidden"
          ]}
        >
          <%= cond do %>
            <% @composing? -> %>
              <.compose folder={@folder} busy={@busy == :append} />
            <% @selected -> %>
              <.message
                summary={@page && Enum.find(@page.messages, &(&1.sequence == @selected))}
                message={@message}
                folder={@folder}
                top={@top}
                sequence={@selected}
                tab={@tab}
              />
            <% true -> %>
              <.empty>Select a message to read it</.empty>
          <% end %>
        </section>
      </main>

      <.call_log entries={@session.log} open?={@log?} />
    </div>
    """
  end

  # sample mail is only offered for a local server, never for a real account
  defp local?(account), do: String.ends_with?(account, ["@ localhost", "@ 127.0.0.1"])

  attr :rest, :global, include: ~w(disabled type)
  slot :inner_block, required: true

  defp button(assigns) do
    ~H"""
    <button
      class="cursor-pointer rounded-md border border-slate-300 bg-white px-3 py-1.5 text-sm hover:bg-slate-50 focus-visible:outline-2 focus-visible:outline-sky-600 disabled:opacity-50 aria-pressed:border-sky-300 aria-pressed:bg-sky-50 aria-pressed:text-sky-800"
      {@rest}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :rest, :global, include: ~w(type value required autocomplete)

  defp field(assigns) do
    ~H"""
    <label class="flex flex-col gap-1 text-sm text-slate-600">
      {@label}
      <input
        name={@name}
        class="rounded-md border border-slate-300 px-3 py-2 text-base text-slate-900 focus-visible:outline-2 focus-visible:outline-sky-600"
        {@rest}
      />
    </label>
    """
  end

  defp connect_form(assigns) do
    ~H"""
    <div class="flex min-h-0 flex-1 flex-col items-center gap-4 overflow-auto pt-8">
      <form
        id="connect"
        phx-submit="connect"
        phx-update="ignore"
        class="flex w-full max-w-md flex-col gap-4 rounded-lg border border-slate-200 bg-white p-6 shadow-sm"
      >
        <h2 class="text-lg font-semibold">Connect to a mailbox</h2>
        <p class="text-sm text-slate-600">
          The form is filled in for the GreenMail server of <code>docker compose up -d mail</code>,
          which accepts any user and password.
        </p>
        <.field name="host" label="Host" value="localhost" required />
        <div class="flex items-end gap-4">
          <.field name="port" label="Port" type="number" value="3143" required />
          <label class="flex items-center gap-2 pb-2 text-sm">
            <input type="checkbox" name="tls" value="true" /> TLS (port 993)
          </label>
        </div>
        <.field name="username" label="User" value="dev@example.com" required autocomplete="off" />
        <.field
          name="password"
          label="Password"
          type="password"
          value="password"
          required
          autocomplete="off"
        />
        <.button type="submit" disabled={@busy}>Connect</.button>
      </form>
      <section class="flex w-full max-w-md flex-col gap-3 rounded-lg border border-slate-200 bg-white p-6 shadow-sm">
        <h2 class="text-lg font-semibold">Or try a server that misbehaves</h2>
        <p class="text-sm text-slate-600">
          Built in, to see how Blop copes. Each folder is one scenario.
        </p>
        <.button phx-click="connect_fake" disabled={@busy}>Connect to the fake server</.button>
      </section>
    </div>
    """
  end

  defp folders(assigns) do
    ~H"""
    <nav
      aria-label="Folders"
      class="min-h-0 min-w-0 overflow-auto rounded-lg border border-slate-200 bg-white p-2 shadow-sm"
    >
      <ul class="flex gap-0.5 md:flex-col">
        <li :for={folder <- Enum.filter(@folders, &Mail.selectable?/1)}>
          <.link
            patch={path(folder.name)}
            aria-current={folder.name == @current && "page"}
            class="flex items-center gap-2.5 rounded-md border-l-4 border-l-transparent px-2.5 py-2 text-sm hover:bg-slate-100 focus-visible:outline-2 focus-visible:outline-sky-600 aria-[current=page]:border-l-sky-500 aria-[current=page]:bg-sky-50 aria-[current=page]:font-medium aria-[current=page]:text-sky-800"
          >
            <.folder_icon kind={Mail.folder_kind(folder)} />
            <span class="truncate">{Mail.folder_label(folder)}</span>
          </.link>
        </li>
      </ul>
    </nav>
    """
  end

  defp folder_icon(assigns) do
    assigns = assign(assigns, class: "h-5 w-5 shrink-0 text-slate-400")

    ~H"""
    <%= case @kind do %>
      <% :inbox -> %>
        <Heroicons.inbox class={@class} />
      <% :sent -> %>
        <Heroicons.paper_airplane class={@class} />
      <% :drafts -> %>
        <Heroicons.pencil_square class={@class} />
      <% :trash -> %>
        <Heroicons.trash class={@class} />
      <% :junk -> %>
        <Heroicons.exclamation_triangle class={@class} />
      <% :archive -> %>
        <Heroicons.archive_box class={@class} />
      <% :folder -> %>
        <Heroicons.folder class={@class} />
    <% end %>
    """
  end

  defp message_list(assigns) do
    ~H"""
    <section
      aria-label="Messages"
      class={[
        "flex min-h-0 min-w-0 flex-col overflow-hidden rounded-lg border border-slate-200 bg-white shadow-sm",
        @hidden_on_phone && "max-md:hidden"
      ]}
    >
      <.empty :if={@page && @page.messages == []}>This folder is empty</.empty>
      <%= if @page && @page.messages != [] do %>
        <ul id="messages" class="min-h-0 flex-1 divide-y divide-slate-100 overflow-y-auto">
          <li :for={mail <- @page.messages}>
            <.link
              patch={path(@folder, @top, mail.sequence)}
              aria-current={mail.sequence == @selected && "true"}
              class="block border-l-4 border-l-transparent px-4 py-3 hover:bg-slate-50 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-sky-600 aria-[current=true]:border-l-sky-500 aria-[current=true]:bg-sky-50"
            >
              <span class="flex items-baseline justify-between gap-3">
                <span class={["truncate", !mail.seen? && "font-semibold"]}>
                  {mail.sender}<span :if={!mail.seen?} class="sr-only"> (unread)</span>
                </span>
                <time class="shrink-0 text-xs tabular-nums text-slate-500">
                  {date(mail.date, "%Y-%m-%d")}
                </time>
              </span>
              <span class="mt-0.5 flex items-center gap-2 text-sm text-slate-600">
                <span class="truncate">{mail.subject}</span>
                <Heroicons.paper_clip
                  :if={mail.attachments?}
                  class="h-4 w-4 shrink-0 text-slate-400"
                />
              </span>
            </.link>
          </li>
        </ul>
        <footer class="flex items-center justify-between border-t border-slate-200 bg-slate-50 px-3 py-2 text-sm">
          <.page_link to={@page.newer && newer_path(@folder, @page)}>← Newer</.page_link>
          <span class="tabular-nums text-slate-500">
            {@page.total - @page.top + 1}–{@page.total - @page.top + length(@page.messages)} / {@page.total}
          </span>
          <.page_link to={@page.older && path(@folder, @page.older)}>Older →</.page_link>
        </footer>
      <% end %>
    </section>
    """
  end

  defp page_link(assigns) do
    ~H"""
    <.link :if={@to} patch={@to} class="rounded-md px-2 py-1 hover:bg-slate-200">
      {render_slot(@inner_block)}
    </.link>
    <span :if={!@to} class="px-2 py-1 text-slate-300">{render_slot(@inner_block)}</span>
    """
  end

  defp message(assigns) do
    ~H"""
    <div class="border-b border-slate-200 px-4 pt-3">
      <.link patch={path(@folder, @top)} class="text-sm text-sky-700 md:hidden">← Back</.link>
      <%= if @summary do %>
        <div class="flex items-start justify-between gap-3">
          <h2 class="min-w-0 break-words text-lg font-semibold">{@summary.subject}</h2>
          <.button phx-click="seen" phx-value-seen={to_string(!@summary.seen?)}>
            Mark {if @summary.seen?, do: "unread", else: "read"}
          </.button>
        </div>
        <dl class="mt-2 grid grid-cols-[auto_minmax(0,1fr)] gap-x-3 gap-y-0.5 text-sm">
          <dt class="text-slate-500">From</dt>
          <dd class="break-words">{@summary.from}</dd>
          <dt class="text-slate-500">To</dt>
          <dd class="break-words">{@summary.to}</dd>
          <dt class="text-slate-500">Date</dt>
          <dd class="tabular-nums">{date(@summary.date, "%Y-%m-%d %H:%M %Z")}</dd>
        </dl>
      <% else %>
        <h2 class="text-lg font-semibold">Message {@sequence}</h2>
      <% end %>
      <div :if={@message && @message.attachments != []} class="mt-3 flex flex-wrap gap-2">
        <a
          :for={part <- @message.attachments}
          href={content_path("/part", @folder, @sequence, part.section)}
          download
          class="inline-flex max-w-full items-center gap-1.5 rounded-full border border-slate-200 bg-slate-50 px-3 py-1 text-sm hover:bg-slate-100"
        >
          <Heroicons.paper_clip class="h-4 w-4 shrink-0 text-slate-500" />
          <span class="truncate">{Mail.filename(part) || "part-#{part.section}"}</span>
        </a>
      </div>
      <div class="mt-3 flex gap-4 text-sm">
        <button
          :for={{tab, label} <- [{"message", "Message"}, {"parts", "Parts"}, {"source", "Source"}]}
          phx-click="tab"
          phx-value-tab={tab}
          aria-pressed={to_string(@tab == tab)}
          class="cursor-pointer border-b-2 border-transparent pb-2 text-slate-600 aria-pressed:border-sky-500 aria-pressed:text-sky-800"
        >
          {label}
        </button>
      </div>
    </div>
    <%= if @message do %>
      <.parts :if={@tab == "parts"} parts={@message.parts} folder={@folder} sequence={@sequence} />
      <.content
        :if={@tab == "message" && @message.body}
        src={content_path("/body", @folder, @sequence, @message.body.section)}
      />
      <.empty :if={@tab == "message" && !@message.body}>This message has no text</.empty>
      <.content :if={@tab == "source"} src={content_path("/source", @folder, @sequence, nil)} />
    <% end %>
    """
  end

  defp content(assigns) do
    ~H"""
    <iframe title="Message content" src={@src} sandbox class="min-h-0 w-full flex-1 bg-white"></iframe>
    """
  end

  defp parts(assigns) do
    ~H"""
    <div class="min-h-0 flex-1 overflow-auto p-4">
      <table class="w-full text-left text-sm">
        <thead class="text-slate-500">
          <tr>
            <th :for={h <- ~w(Section Type Encoding Size Details)} class="py-1 pr-4 font-medium">
              {h}
            </th>
          </tr>
        </thead>
        <tbody class="divide-y divide-slate-100 align-top">
          <tr :for={part <- @parts}>
            <td class="py-2 pr-4">
              <a
                href={content_path("/part", @folder, @sequence, part.section)}
                download
                class="text-sky-700 underline"
              >
                {part.section}
              </a>
            </td>
            <td class="py-2 pr-4">{part.type}/{part.subtype}</td>
            <td class="py-2 pr-4">{part.encoding}</td>
            <td class="py-2 pr-4 tabular-nums">{part.size}</td>
            <td class="break-all py-2 font-mono text-xs">
              {inspect(Map.take(part, [:params, :disposition, :id]))}
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp compose(assigns) do
    ~H"""
    <form
      id="compose"
      phx-submit="append"
      class="flex min-h-0 flex-1 flex-col gap-3 overflow-auto p-4"
    >
      <h2 class="text-lg font-semibold">Append a message</h2>
      <p class="text-sm text-slate-600">
        This stores the message in the current folder with APPEND. Nothing is sent.
      </p>
      <.field name="to" label="To" value="dev@example.com" required />
      <.field name="subject" label="Subject" value="Hello from Blop" required />
      <label class="flex flex-1 flex-col gap-1 text-sm text-slate-600">
        Text <textarea
          name="text"
          class="min-h-32 flex-1 rounded-md border border-slate-300 px-3 py-2 text-base text-slate-900"
        >World!</textarea>
      </label>
      <div class="flex gap-2">
        <.button type="submit" disabled={@busy}>Append</.button>
        <.button type="button" phx-click="compose">Cancel</.button>
      </div>
    </form>
    """
  end

  defp call_log(assigns) do
    ~H"""
    <section
      aria-label="Blop calls"
      class="shrink-0 overflow-hidden rounded-lg border border-slate-200 bg-white text-sm shadow-sm"
    >
      <button
        phx-click="log"
        aria-expanded={to_string(@open?)}
        class="flex w-full cursor-pointer gap-3 px-4 py-2 text-left hover:bg-slate-50"
      >
        <span class="shrink-0 font-medium">{if @open?, do: "▾", else: "▸"} Blop calls</span>
        <span
          :if={!@open? && @entries != []}
          class="truncate font-mono text-xs leading-5 text-slate-500"
        >
          {hd(@entries).call} · {hd(@entries).ms} ms
        </span>
      </button>
      <ol :if={@open?} class="h-64 divide-y divide-slate-100 overflow-auto border-t border-slate-200">
        <li :for={entry <- @entries} id={"call-#{entry.id}"} class="px-4 py-2 font-mono text-xs">
          <div class="flex gap-3">
            <span class="shrink-0 text-slate-400">{entry.at}</span>
            <span class={["min-w-0 flex-1 break-all", !entry.ok? && "text-red-700"]}>{entry.call}</span>
            <span class="shrink-0 tabular-nums text-slate-500">{entry.ms} ms</span>
          </div>
          <div class="mt-1 whitespace-pre-wrap break-all text-slate-500">{entry.result}</div>
        </li>
      </ol>
    </section>
    """
  end

  defp empty(assigns) do
    ~H"""
    <div class="flex flex-1 flex-col items-center justify-center gap-2 p-8 text-center text-slate-500">
      <Heroicons.envelope class="h-12 w-12 text-slate-300" />
      <p class="text-sm">{render_slot(@inner_block)}</p>
    </div>
    """
  end

  defp date(%DateTime{} = date, format), do: Calendar.strftime(date, format)
  defp date(nil, _format), do: ""
  defp date(other, _format), do: describe(other)

  defp path(folder, top \\ nil, sequence \\ nil) do
    "/?" <> query(folder: folder, top: top, sequence: sequence)
  end

  # The newest page has no `top`, or mail that arrives later would not show on it.
  defp newer_path(folder, %{newer: total, total: total}), do: path(folder)
  defp newer_path(folder, %{newer: newer}), do: path(folder, newer)

  defp content_path(path, folder, sequence, section) do
    path <> "?" <> query(folder: folder, sequence: sequence, section: section)
  end

  defp query(params), do: params |> Enum.reject(&is_nil(elem(&1, 1))) |> URI.encode_query()
end
