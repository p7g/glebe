# Naming

The language is called Glebe. Use `Glebe` as the top Elixir module and
prefix every library module with it. Use `:glebe` as the Mix app name,
`glebe_` as the prefix for Erlang modules (the lexer and parser), and
`.glebe` as the source file extension.

Keep the syntax experiments in `experiments/` under the `Experiments`
prefix, so they never share a module name with the library.
