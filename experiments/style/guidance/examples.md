# How to lay out a program

**A kind of record gets a module of its own, with no actor in it.** One function makes the record with every key it will ever have, `nil` for those that are filled in later, so all other code reads `loan["returned"]` and never needs `Map.get`. The functions that read or change the record stand next to it. An actor that keeps records calls them.

```
// loan.glebe

/// Returns a new loan of `book` to `reader`, due on day `due`.
fn new(book, reader, due) {
  return {"book": book, "reader": reader, "due": due, "renewals": 0, "returned": nil}
}

/// Extends `loan` by 14 days. Raises `returned` once the book is back.
fn renew(loan) {
  if loan["returned"] != nil {
    raise {"kind": "returned", "message": loan["book"] + " is back already"}
  }
  loan["due"] += 14
  loan["renewals"] += 1
}

/// Returns whether `loan` is late on day `today`.
fn is_late(loan, today) {
  return loan["returned"] == nil && today > loan["due"]
}
```

**An actor's messages stay inside its module.** Next to the actor stand a function that starts it and one function for each message. Other modules call those, so a misspelled name or a missing argument fails when the code loads, not when it runs.

```
// counter.glebe

actor Counter {
  count = 0

  on initialize(count) { this.count = count }

  on add(n) {
    this.count += n
    return this.count
  }
}

/// Starts a counter at `count` and returns a reference to it.
fn start(count) {
  let counter = spawn(Counter)[0]
  call(counter, (:initialize, count))
  return counter
}

/// Adds `n` to `counter` and returns the new count.
fn add(counter, n) {
  return call(counter, (:add, n))
}
```

Elsewhere, after `import "counter"`, write `Counter.add(visits, 1)`, never `call(visits, (:add, 1))`.

**A thing with a life of its own gets an actor of its own.** Give each one an actor when it has a name or an owner, keeps its own state between messages, and goes on independently of the others, so that one that is slow or fails holds up none of the rest. Keep things as records in one actor when that actor works through them together, or when they only change as a step of its own work.

```
// downloads.glebe
import "download"

/// Starts one `Download` per URL and finds them by it.
actor Downloads {
  by_url = {}

  on start(url) {
    this.by_url[url] = Download.start(url)
  }

  on progress(url) {
    return Download.progress(this.by_url[url])
  }
}
```

`Downloads` holds only references. What a download has fetched, its retries and its errors are fields of its own `Download` actor.
