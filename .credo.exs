%{
  configs: [
    %{
      name: "default",
      strict: true,
      checks: [
        {Credo.Check.Refactor.CyclomaticComplexity, max_complexity: 12},
        {Credo.Check.Refactor.FunctionArity, max_arity: 9},
        {Credo.Check.Refactor.Nesting, max_nesting: 3}
      ]
    }
  ]
}
