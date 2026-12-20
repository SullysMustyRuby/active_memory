defmodule ActiveMemory.SandboxTest do
  # The sandbox flag is VM-wide, so these tests turn it on and off around each
  # test and cannot share the VM with async tests.
  use ExUnit.Case, async: false

  alias ActiveMemory.Sandbox
  alias ActiveMemory.Sandbox.NoCheckoutError
  alias ActiveMemory.Sandbox.Server
  alias Test.Support.Dogs.Dog
  alias Test.Support.Dogs.Store, as: DogStore
  alias Test.Support.Multi.{Gizmo, Widget}
  alias Test.Support.People.Person
  alias Test.Support.People.Store, as: PeopleStore
  alias Test.Support.ProcessHelper
  alias Test.Support.SandboxHelper
  alias Test.Support.Ttl.Token
  alias Test.Support.Ttl.TokenStore

  defmodule ProtectedTable do
    use ActiveMemory.Table, type: :ets, options: [access: :protected]

    attributes do
      field(:name)
    end
  end

  defmodule ProtectedStore do
    use ActiveMemory.Store, table: ActiveMemory.SandboxTest.ProtectedTable
  end

  # A target whose second table cannot be checked out, for a checkout that fails
  # part-way.
  defmodule BrokenTable do
    def __attributes__(:adapter), do: :unsupported
  end

  defmodule PartialRepo do
    def __tables__, do: [Test.Support.Multi.Widget, ActiveMemory.SandboxTest.BrokenTable]
  end

  defmodule EtsRepo do
    use ActiveMemory.ActiveRepo, tables: [Test.Support.Multi.Widget, Test.Support.Multi.Gizmo]
  end

  setup do
    # DogStore's before_init writes "Blue" to the real Dog table, so a checkout
    # that leaked through to the real table would see it.
    ProcessHelper.stop(DogStore)
    {:ok, _pid} = DogStore.start_link()
    assert {:ok, %Dog{name: "Blue"}} = DogStore.one(%{name: "Blue"})

    :ok = Sandbox.start()

    on_exit(fn ->
      Sandbox.stop()
      ProcessHelper.stop(DogStore)

      # The table heir keeps the real table after the store stops; other test
      # modules expect no Dog table to exist.
      case :ets.whereis(Dog) do
        :undefined -> :ok
        _table_ref -> :ets.delete(Dog)
      end
    end)

    :ok
  end

  describe "__use_shared__/1" do
    test "makes the calling process use the real table" do
      result =
        run_without_callers(fn ->
          :ok = Sandbox.__use_shared__([Dog])
          DogStore.one(%{name: "Blue"})
        end)

      assert {:ok, %Dog{name: "Blue"}} = result
    end
  end

  describe "allow/2" do
    test "lets a process without the owner in $callers use the owner's checkout" do
      :ok = Sandbox.checkout(DogStore)
      {:ok, _dog} = DogStore.write(%Dog{name: "gem"})
      test_pid = self()

      task =
        Task.async(fn ->
          Process.delete(:"$callers")
          send(test_pid, {:ready, self()})
          assert_receive :go
          DogStore.all()
        end)

      assert_receive {:ready, task_pid}
      :ok = Sandbox.allow(DogStore, task_pid)
      send(task_pid, :go)

      assert [%Dog{name: "gem"}] = Task.await(task)
    end

    test "a process that is not allowed has no checkout" do
      :ok = Sandbox.checkout(DogStore)

      assert :raised =
               run_without_callers(fn ->
                 try do
                   DogStore.all()
                 rescue
                   NoCheckoutError -> :raised
                 end
               end)
    end

    test "an allowed process keeps its Mnesia checkout after the owner exits" do
      start_people_store()
      test_pid = self()

      {:ok, worker} =
        Task.start(fn ->
          Process.delete(:"$callers")

          receive do
            :go ->
              written = PeopleStore.write(%Person{first: "orphan", last: "sandboxed"})
              send(test_pid, {:wrote, written, Sandbox.resolve(Person)})
          end

          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn -> Process.exit(worker, :kill) end)

      owner =
        Task.async(fn ->
          :ok = Sandbox.checkout(PeopleStore)
          :ok = Sandbox.allow(PeopleStore, worker)
          Sandbox.resolve(Person)
        end)

      ref = Process.monitor(owner.pid)
      owner_table = Task.await(owner)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}

      :ok = Sandbox.checkout(PeopleStore)
      refute Sandbox.resolve(Person) == owner_table

      send(worker, :go)
      assert_receive {:wrote, {:ok, %Person{first: "orphan"}}, ^owner_table}
      assert [] == PeopleStore.all()
    end

    test "raises when the caller has no checkout" do
      assert_raise ArgumentError, ~r/no checkout/, fn ->
        Sandbox.allow(DogStore, self())
      end
    end
  end

  describe "checkout/1" do
    test "gives the caller an empty table, apart from the real one" do
      :ok = Sandbox.checkout(DogStore)

      assert [] == DogStore.all()
      assert 0 == DogStore.count()
    end

    test "writes and reads go to the checkout" do
      :ok = Sandbox.checkout(DogStore)

      {:ok, _dog} = DogStore.write(%Dog{name: "gem", breed: "Lab"})

      assert {:ok, %Dog{breed: "Lab"}} = DogStore.one(%{name: "gem"})
      assert {:ok, %Dog{name: "gem"}} = DogStore.withdraw(%{name: "gem"})
      assert [] == DogStore.all()

      Sandbox.shared(DogStore)
      assert {:error, :not_found} = DogStore.one(%{name: "gem"})
    end

    test "two processes' checkouts do not see each other's records" do
      reads =
        ["Lab", "Husky"]
        |> Enum.map(fn breed ->
          Task.async(fn ->
            :ok = Sandbox.checkout(DogStore)
            {:ok, _dog} = DogStore.write(%Dog{name: "gem", breed: breed})
            {breed, DogStore.all()}
          end)
        end)
        |> Task.await_many()

      assert [{"Lab", [%Dog{breed: "Lab"}]}, {"Husky", [%Dog{breed: "Husky"}]}] = reads
    end

    test "a $callers task keeps its Mnesia checkout after the owner exits" do
      start_people_store()
      test_pid = self()

      owner =
        Task.async(fn ->
          :ok = Sandbox.checkout(PeopleStore)
          owner_pid = self()

          # Unlinked, so it outlives the owner; it carries the owner in $callers.
          {:ok, holder} =
            Task.start(fn ->
              [] = PeopleStore.all()
              send(owner_pid, {:holding, self()})

              receive do
                :go ->
                  written = PeopleStore.write(%Person{first: "orphan", last: "sandboxed"})
                  send(test_pid, {:wrote, written, Sandbox.resolve(Person)})
              end
            end)

          assert_receive {:holding, ^holder}, 1_000
          {holder, Sandbox.resolve(Person)}
        end)

      ref = Process.monitor(owner.pid)
      {holder, owner_table} = Task.await(owner)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      on_exit(fn -> Process.exit(holder, :kill) end)

      :ok = Sandbox.checkout(PeopleStore)
      refute Sandbox.resolve(Person) == owner_table

      send(holder, :go)
      assert_receive {:wrote, {:ok, %Person{first: "orphan"}}, ^owner_table}
      assert [] == PeopleStore.all()
    end

    test "a task three levels down reaches the test's Mnesia checkout" do
      start_people_store()
      :ok = Sandbox.checkout(PeopleStore)

      nested = fn fun -> Task.await(Task.async(fun)) end

      reached =
        nested.(fn ->
          nested.(fn ->
            nested.(fn ->
              {:ok, _person} = PeopleStore.write(%Person{first: "deep", last: "sandboxed"})
              Sandbox.resolve(Person)
            end)
          end)
        end)

      assert reached == Sandbox.resolve(Person)
      assert [%Person{first: "deep"}] = PeopleStore.all()
    end

    test "a Mnesia checkout with two allowed workers returns to the pool after both exit" do
      start_people_store()
      [first, second] = Enum.map(1..2, fn _n -> start_idle_worker() end)

      owner =
        Task.async(fn ->
          :ok = Sandbox.checkout(PeopleStore)
          :ok = Sandbox.allow(PeopleStore, first)
          :ok = Sandbox.allow(PeopleStore, second)
          {:ok, _person} = PeopleStore.write(%Person{first: "erin", last: "sandboxed"})
          Sandbox.resolve(Person)
        end)

      owner_table = Task.await(owner)
      :ok = Server.await_exit_handled(owner.pid)
      assert {:lent, holders} = SandboxHelper.lending(%{pool_table: owner_table, table: Person})
      assert MapSet.new([first, second]) == holders

      stop_worker(first)
      assert {:lent, holders} = SandboxHelper.lending(%{pool_table: owner_table, table: Person})
      assert MapSet.new([second]) == holders

      stop_worker(second)
      assert :free = SandboxHelper.lending(%{pool_table: owner_table, table: Person})

      # The table just returned is the next one lent, and it comes back empty.
      assert {^owner_table, []} =
               run_without_callers(fn ->
                 :ok = Sandbox.checkout(PeopleStore)
                 {Sandbox.resolve(Person), PeopleStore.all()}
               end)
    end

    test "a Mnesia checkout stays with its owner after an allowed worker exits first" do
      start_people_store()
      :ok = Sandbox.checkout(PeopleStore)
      owner_table = Sandbox.resolve(Person)
      worker = start_idle_worker()
      :ok = Sandbox.allow(PeopleStore, worker)

      stop_worker(worker)

      assert {:lent, holders} = SandboxHelper.lending(%{pool_table: owner_table, table: Person})
      assert MapSet.new([self()]) == holders
      {:ok, _person} = PeopleStore.write(%Person{first: "erin", last: "sandboxed"})
      assert [%Person{first: "erin"}] = PeopleStore.all()
    end

    test "a checkout that fails part-way leaves what it made owned by the caller" do
      assert_raise ArgumentError, ~r/does not support/, fn -> Sandbox.checkout(PartialRepo) end

      owner_pid = self()
      assert {:ok, tid, ^owner_pid} = ActiveMemory.Sandbox.Server.lookup(owner_pid, Widget)
      assert is_reference(tid)
    end

    test "reads in a checkout hide an expired record" do
      :ok = Sandbox.checkout(TokenStore)
      {:ok, _token} = TokenStore.write(%Token{name: "reset", value: "abc"})

      # expires_at is the record's last element; set it in the past, so the
      # record is still in the checkout but expired.
      checkout = Sandbox.resolve(Token)
      [record] = :ets.tab2list(checkout)
      true = :ets.insert(checkout, put_elem(record, tuple_size(record) - 1, 0))

      assert 1 == :ets.info(checkout, :size)
      assert [] == TokenStore.all()
      assert {:error, :not_found} = TokenStore.one(%{name: "reset"})
    end

    test "a Task started by the test uses the test's checkout" do
      :ok = Sandbox.checkout(DogStore)

      {:ok, _dog} = Task.await(Task.async(fn -> DogStore.write(%Dog{name: "gem"}) end))

      assert {:ok, %Dog{name: "gem"}} = DogStore.one(%{name: "gem"})
    end

    test "the checkout is deleted when its owner exits" do
      task =
        Task.async(fn ->
          :ok = Sandbox.checkout(DogStore)
          Sandbox.resolve(Dog)
        end)

      ref = Process.monitor(task.pid)
      tid = Task.await(task)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}

      assert :undefined == :ets.info(tid)
    end

    test "a Task can write to the checkout of a table declared :protected" do
      :ok = Sandbox.checkout(ProtectedStore)

      write = Task.async(fn -> ProtectedStore.write(%ProtectedTable{name: "gem"}) end)
      assert {:ok, _record} = Task.await(write)

      assert {:ok, %ProtectedTable{name: "gem"}} = ProtectedStore.one(%{name: "gem"})
    end

    test "checks out every table of an ActiveRepo" do
      :ok = Sandbox.checkout(EtsRepo)

      for table <- [Widget, Gizmo] do
        assert is_reference(Sandbox.resolve(table))
        assert [] == EtsRepo.all(table)
      end
    end

    test "gives the caller an empty Mnesia table, apart from the real one" do
      start_people_store()
      :ok = Sandbox.checkout(PeopleStore)

      name = Sandbox.resolve(Person)
      assert is_atom(name) and name != Person
      assert [] == PeopleStore.all()
      assert 0 == PeopleStore.count()
    end

    test "Mnesia writes, indexed queries and withdraw go to the checkout" do
      start_people_store()
      :ok = Sandbox.checkout(PeopleStore)

      {:ok, _person} = PeopleStore.write(%Person{first: "erin", last: "sandboxed", age: 55})

      assert {:ok, [%Person{first: "erin"}]} = PeopleStore.select(%{last: "sandboxed"})
      assert {:ok, %Person{first: "erin"}} = PeopleStore.withdraw(%{last: "sandboxed"})
      assert [] == PeopleStore.all()

      {:ok, _person} = PeopleStore.write(%Person{first: "laura", last: "sandboxed"})
      Sandbox.shared(PeopleStore)
      assert {:error, :not_found} = PeopleStore.one(%{last: "sandboxed"})
    end

    test "two processes' Mnesia checkouts do not see each other's records" do
      start_people_store()

      reads =
        ["erin", "laura"]
        |> Enum.map(fn first ->
          Task.async(fn ->
            :ok = Sandbox.checkout(PeopleStore)
            {:ok, _person} = PeopleStore.write(%Person{first: first, last: "sandboxed"})
            {first, PeopleStore.all()}
          end)
        end)
        |> Task.await_many()

      assert [{"erin", [%Person{first: "erin"}]}, {"laura", [%Person{first: "laura"}]}] = reads
    end

    test "a Mnesia checkout made after another owner exits starts empty" do
      start_people_store()

      task =
        Task.async(fn ->
          :ok = Sandbox.checkout(PeopleStore)
          {:ok, _person} = PeopleStore.write(%Person{first: "erin", last: "sandboxed"})
        end)

      ref = Process.monitor(task.pid)
      Task.await(task)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}

      :ok = Sandbox.checkout(PeopleStore)
      assert [] == PeopleStore.all()
    end

    test "raises when the sandbox is not started" do
      Sandbox.stop()

      assert_raise ArgumentError, ~r/not started/, fn -> Sandbox.checkout(DogStore) end
    end
  end

  describe "resolve/1" do
    test "returns the table itself when the sandbox is not started" do
      Sandbox.stop()

      assert Dog == Sandbox.resolve(Dog)
    end

    test "returns the caller's checkout" do
      :ok = Sandbox.checkout(DogStore)

      assert is_reference(Sandbox.resolve(Dog))
    end

    test "skips a caller on another node instead of crashing" do
      result =
        run_without_callers(fn ->
          Process.put(:"$callers", [remote_pid()])

          try do
            Sandbox.resolve(Dog)
          rescue
            error -> error
          end
        end)

      assert %NoCheckoutError{} = result
    end

    test "raises NoCheckoutError with no checkout by default" do
      assert_raise NoCheckoutError, ~r/Test.Support.Dogs.Dog/, fn -> Sandbox.resolve(Dog) end
    end

    test "returns the real table with no checkout in on_missing_checkout: :shared mode" do
      Sandbox.stop()
      :ok = Sandbox.start(on_missing_checkout: :shared)

      assert Dog == Sandbox.resolve(Dog)
      assert {:ok, %Dog{name: "Blue"}} = DogStore.one(%{name: "Blue"})
    end
  end

  describe "shared/1" do
    test "makes the caller use the real table" do
      :ok = Sandbox.shared(DogStore)

      assert Dog == Sandbox.resolve(Dog)
      assert {:ok, %Dog{name: "Blue"}} = DogStore.one(%{name: "Blue"})
    end
  end

  describe "start/1" do
    test "raises for an unknown on_missing_checkout value" do
      assert_raise ArgumentError, ~r/on_missing_checkout/, fn ->
        Sandbox.start(on_missing_checkout: :ignore)
      end
    end

    test "can be called again while started" do
      assert :ok = Sandbox.start()
    end
  end

  describe "stop/0" do
    test "turns the sandbox off and stops its server" do
      :ok = Sandbox.checkout(DogStore)
      assert is_reference(Sandbox.resolve(Dog))

      :ok = Sandbox.stop()

      assert Dog == Sandbox.resolve(Dog)
      assert nil == Process.whereis(ActiveMemory.Sandbox.Server)
    end
  end

  # PeopleStore seeds the real Person table, so a checkout that leaked through
  # to it would see records.
  defp start_people_store do
    ProcessHelper.stop(PeopleStore)
    {:ok, _pid} = PeopleStore.start_link()

    on_exit(fn ->
      ProcessHelper.stop(PeopleStore)
      :mnesia.delete_table(Person)
    end)

    # Read straight from Mnesia: the sandbox is started and this process has no
    # checkout, so PeopleStore.count/0 would raise.
    assert :mnesia.table_info(Person, :size) > 0
  end

  # A pid that names another node, built from this process's own pid by swapping
  # the node name for one of the same length, so no second node is needed.
  defp remote_pid do
    name = Atom.to_string(node())
    other = String.duplicate("x", byte_size(name))

    self()
    |> :erlang.term_to_binary()
    |> :binary.replace(name, other)
    |> :erlang.binary_to_term()
  end

  # A process without this test in `$callers` that waits for `:stop`.
  defp start_idle_worker do
    {:ok, worker} =
      Task.start(fn ->
        Process.delete(:"$callers")
        receive(do: (:stop -> :ok))
      end)

    on_exit(fn -> Process.exit(worker, :kill) end)
    worker
  end

  defp stop_worker(worker) do
    send(worker, :stop)
    :ok = Server.await_exit_handled(worker)
  end

  # Runs `fun` in a process that does not carry this test in `$callers`, so it
  # has no checkout unless it makes one.
  defp run_without_callers(fun) do
    Task.async(fn ->
      Process.delete(:"$callers")
      fun.()
    end)
    |> Task.await()
  end
end
