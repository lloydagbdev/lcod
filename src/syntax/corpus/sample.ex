# A tiny task board, written for the syntax corpus.
defmodule Board.Task do
  @moduledoc """
  One task on a board.
  """

  defstruct [:id, :title, :status, :tags]

  @type status :: :todo | :doing | :done

  @spec new(integer, String.t(), keyword) :: %__MODULE__{}
  def new(id, title, opts \\ []) do
    %__MODULE__{
      id: id,
      title: String.trim(title),
      status: Keyword.get(opts, :status, :todo),
      tags: Keyword.get(opts, :tags, [])
    }
  end

  def done?(%__MODULE__{status: status}), do: status == :done

  def label(%__MODULE__{} = task) do
    case task.status do
      :todo -> "TODO"
      :doing -> "DOING"
      :done -> "DONE"
    end
  end
end

defprotocol Board.Renderable do
  @doc "Render the value as a short line."
  def line(value)
end

defimpl Board.Renderable, for: Board.Task do
  def line(task) do
    "#{task.id}: #{task.title} (#{Board.Task.label(task)})"
  end
end

defmodule Board do
  @moduledoc "An in-memory board."

  alias Board.Task
  require Logger

  defstruct tasks: %{}, next_id: 1

  def add(%__MODULE__{tasks: tasks, next_id: id} = board, title, opts \\ []) do
    task = Task.new(id, title, opts)
    %{board | tasks: Map.put(tasks, id, task), next_id: id + 1}
  end

  def complete(%__MODULE__{tasks: tasks} = board, id) do
    case Map.fetch(tasks, id) do
      {:ok, task} ->
        updated = %{task | status: :done}
        Logger.info("completed #{updated.title}")
        %{board | tasks: Map.put(tasks, id, updated)}

      :error ->
        {:error, :not_found}
    end
  end

  def open_tasks(%__MODULE__{tasks: tasks}) do
    tasks
    |> Map.values()
    |> Enum.reject(&Task.done?/1)
    |> Enum.sort_by(& &1.id)
  end

  def summary(board) do
    counts =
      board
      |> open_tasks()
      |> Enum.frequencies_by(& &1.status)

    ~s(todo=#{Map.get(counts, :todo, 0)} doing=#{Map.get(counts, :doing, 0)})
  end

  def numbers do
    [
      integer: 42,
      float: 3.14,
      negative: -7,
      hex: 0xFF,
      char: ?Z,
      atom: :ok,
      list: [1, 2, 3],
      tuple: {:ok, "done"},
      range: 1..10
    ]
  end

  def demo do
    board =
      %__MODULE__{}
      |> add("Write the sample")
      |> add("Check the colours", tags: ["syntax"])

    if map_size(board.tasks) > 0 do
      IO.puts(summary(board))
    else
      IO.puts("nothing to do")
    end
  end
end
