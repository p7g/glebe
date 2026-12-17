%% Grammar for the braces style: `{ }` blocks and explicit `return`.
%% Expression rules are layered by precedence, lowest first, so the grammar
%% needs no precedence declarations. The AST it builds is shared with the
%% do/end style; see Experiments.Syntax for its node shapes.

Nonterminals
body stmts stmt sep block else_part catch_part finally_part
names params params1 args exprs entries entry
expr or_expr and_expr not_expr cmp_expr range_expr add_expr mul_expr unary_expr
postfix primary or_op and_op cmp_op add_op mul_op assign_op.

Terminals
int float string symbol ident
'let' 'fn' 'actor' 'on' 'if' 'else' 'while' 'for' 'in' 'return' 'break'
'continue' 'raise' 'try' 'catch' 'finally' 'import' 'as' 'true' 'false' 'nil'
'and' 'or' 'not' 'is'
'(' ')' '[' ']' '{' '}' ',' '.' ':' ';' '=' '+=' '-=' '*=' '/='
'==' '!=' '<' '<=' '>' '>=' '+' '-' '*' '/' '%' '!' '&&' '||' '=>' '..' '..='
nl comment.

Rootsymbol body.

body -> '$empty' : [].
body -> stmts : '$1'.

stmts -> stmt : ['$1'].
stmts -> stmt sep : ['$1'].
stmts -> stmt sep stmts : ['$1' | '$3'].

sep -> nl : nil.
sep -> ';' : nil.

block -> '{' '}' : [].
block -> '{' stmts '}' : '$2'.

stmt -> 'let' names '=' expr : {'let', line('$1'), '$2', '$4'}.
stmt -> expr assign_op expr : {assign, line('$2'), element(1, '$2'), '$1', '$3'}.
stmt -> expr ',' exprs '=' expr : multi_assign('$1', '$3', '$5').
stmt -> expr : '$1'.
stmt -> comment : {comment, line('$1'), element(2, value('$1'))}.
stmt -> 'if' expr block else_part :
    {Clauses, Else} = '$4',
    {'if', line('$1'), [{'$2', '$3'} | Clauses], Else}.
stmt -> 'while' expr block : {while, line('$1'), '$2', '$3'}.
stmt -> 'for' names 'in' expr block : {for, line('$1'), '$2', '$4', '$5'}.
stmt -> 'return' : {return, line('$1'), nil}.
stmt -> 'return' expr : {return, line('$1'), '$2'}.
stmt -> 'break' : {break, line('$1')}.
stmt -> 'continue' : {continue, line('$1')}.
stmt -> 'raise' expr : {raise, line('$1'), '$2'}.
stmt -> 'try' block catch_part finally_part :
    {Var, Handler} = '$3',
    {'try', line('$1'), '$2', Var, Handler, '$4'}.
stmt -> 'fn' ident '(' params ')' block : {fn_def, line('$1'), value('$2'), '$4', '$6'}.
stmt -> 'actor' ident '(' params ')' block : {actor, line('$1'), value('$2'), '$4', '$6'}.
stmt -> 'actor' ident block : {actor, line('$1'), value('$2'), [], '$3'}.
stmt -> 'on' ident '(' params ')' block : {on, line('$1'), value('$2'), '$4', '$6'}.
stmt -> 'import' string : {import, line('$1'), value('$2'), nil}.
stmt -> 'import' string 'as' ident : {import, line('$1'), value('$2'), value('$4')}.

else_part -> '$empty' : {[], nil}.
else_part -> 'else' block : {[], '$2'}.
else_part -> 'else' 'if' expr block else_part :
    {Clauses, Else} = '$5',
    {[{'$3', '$4'} | Clauses], Else}.

catch_part -> '$empty' : {nil, nil}.
catch_part -> 'catch' ident block : {value('$2'), '$3'}.
catch_part -> 'catch' block : {nil, '$2'}.

finally_part -> '$empty' : nil.
finally_part -> 'finally' block : '$2'.

names -> ident : [value('$1')].
names -> ident ',' names : [value('$1') | '$3'].

params -> '$empty' : [].
params -> params1 : '$1'.
params1 -> ident : [value('$1')].
params1 -> ident ',' params1 : [value('$1') | '$3'].

args -> '$empty' : [].
args -> exprs : '$1'.

exprs -> expr : ['$1'].
exprs -> expr ',' : ['$1'].
exprs -> expr ',' exprs : ['$1' | '$3'].

entries -> entry : ['$1'].
entries -> entry ',' : ['$1'].
entries -> entry ',' entries : ['$1' | '$3'].

entry -> expr ':' expr : {'$1', '$3'}.
entry -> expr '=>' expr : {'$1', '$3'}.

expr -> 'fn' '(' params ')' '=>' expr : {fn, line('$1'), '$3', {arrow, '$6'}}.
expr -> or_expr : '$1'.

or_expr -> or_expr or_op and_expr : binop('$2', '$1', '$3').
or_expr -> and_expr : '$1'.

and_expr -> and_expr and_op not_expr : binop('$2', '$1', '$3').
and_expr -> not_expr : '$1'.

not_expr -> 'not' not_expr : {unop, line('$1'), 'not', '$2'}.
not_expr -> cmp_expr : '$1'.

cmp_expr -> range_expr cmp_op range_expr : binop('$2', '$1', '$3').
cmp_expr -> range_expr : '$1'.

range_expr -> add_expr '..' add_expr : {range, line('$2'), '$1', '$3', false}.
range_expr -> add_expr '..=' add_expr : {range, line('$2'), '$1', '$3', true}.
range_expr -> add_expr : '$1'.

add_expr -> add_expr add_op mul_expr : binop('$2', '$1', '$3').
add_expr -> mul_expr : '$1'.

mul_expr -> mul_expr mul_op unary_expr : binop('$2', '$1', '$3').
mul_expr -> unary_expr : '$1'.

unary_expr -> '-' unary_expr : {unop, line('$1'), '-', '$2'}.
unary_expr -> '!' unary_expr : {unop, line('$1'), '!', '$2'}.
unary_expr -> postfix : '$1'.

postfix -> primary : '$1'.
postfix -> postfix '(' args ')' : call('$1', '$3', line('$2')).
postfix -> postfix '.' ident : {dot, line('$2'), '$1', value('$3')}.
postfix -> postfix '[' expr ']' : {index, line('$2'), '$1', '$3'}.

primary -> int : {lit, line('$1'), value('$1')}.
primary -> float : {lit, line('$1'), value('$1')}.
primary -> string : {lit, line('$1'), value('$1')}.
primary -> 'true' : {lit, line('$1'), true}.
primary -> 'false' : {lit, line('$1'), false}.
primary -> 'nil' : {lit, line('$1'), nil}.
primary -> symbol : {sym, line('$1'), value('$1')}.
primary -> ident : {var, line('$1'), value('$1')}.
primary -> '(' expr ')' : '$2'.
primary -> '(' ')' : {tuple, line('$1'), []}.
primary -> '(' expr ',' ')' : {tuple, line('$1'), ['$2']}.
primary -> '(' expr ',' exprs ')' : {tuple, line('$1'), ['$2' | '$4']}.
primary -> '[' ']' : {list, line('$1'), []}.
primary -> '[' exprs ']' : {list, line('$1'), '$2'}.
primary -> '{' '}' : {map, line('$1'), []}.
primary -> '{' entries '}' : {map, line('$1'), '$2'}.
primary -> 'fn' '(' params ')' block : {fn, line('$1'), '$3', '$5'}.

or_op -> '||' : '$1'.
or_op -> 'or' : '$1'.
and_op -> '&&' : '$1'.
and_op -> 'and' : '$1'.
cmp_op -> '==' : '$1'.
cmp_op -> '!=' : '$1'.
cmp_op -> '<' : '$1'.
cmp_op -> '<=' : '$1'.
cmp_op -> '>' : '$1'.
cmp_op -> '>=' : '$1'.
cmp_op -> 'is' : '$1'.
cmp_op -> 'in' : '$1'.
add_op -> '+' : '$1'.
add_op -> '-' : '$1'.
mul_op -> '*' : '$1'.
mul_op -> '/' : '$1'.
mul_op -> '%' : '$1'.
assign_op -> '=' : '$1'.
assign_op -> '+=' : '$1'.
assign_op -> '-=' : '$1'.
assign_op -> '*=' : '$1'.
assign_op -> '/=' : '$1'.

Erlang code.

line(Token) -> element(2, Token).

value({_, _, Value}) -> Value.

binop({Op, Line}, Left, Right) -> {binop, Line, Op, Left, Right}.

% Returns the statement `a, b = expr`, which unpacks a tuple into names.
multi_assign(First, Rest, Expr) ->
    Targets = [First | Rest],
    Names = [N || {var, _, N} <- Targets],
    case length(Names) =:= length(Targets) of
        true -> {multi_assign, element(2, First), Names, Expr};
        false -> return_error(element(2, First), "only names can be unpacked into")
    end.

%% `x.f(args)` becomes one node, so later passes see the receiver and the name
%% together. `:inc(5)` becomes a message.
call({dot, Line, Receiver, Name}, Args, _) -> {dot_call, Line, Receiver, Name, Args};
call({sym, Line, Name}, Args, _) -> {msg, Line, Name, Args};
call(Callee, Args, Line) -> {call, Line, Callee, Args}.
