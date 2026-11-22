(* A small inventory of a shop, written for the syntax corpus. *)

type category =
  | Fiction
  | History
  | Science

type book = {
  title : string;
  author : string;
  pages : int;
  mutable price : float;
  category : category;
}

exception Empty_catalog

let category_name = function
  | Fiction -> "fiction"
  | History -> "history"
  | Science -> "science"

let is_long book = book.pages > 400

let discounted book percent =
  { book with price = book.price *. (1.0 -. percent /. 100.0) }

module Catalog = struct
  type t = book list ref

  let create () = ref []

  let add catalog book = catalog := book :: !catalog

  let all catalog = List.rev !catalog

  let search catalog query =
    let needle = String.lowercase_ascii query in
    List.filter
      (fun book ->
        String.contains (String.lowercase_ascii book.title) needle.(0))
      (all catalog)

  let total catalog =
    List.fold_left (fun sum book -> sum +. book.price) 0.0 (all catalog)
end

(* Pattern matching, records, variants and a little arithmetic. *)
let describe book =
  match book.category with
  | Fiction -> Printf.sprintf "%s (novel, %d pages)" book.title book.pages
  | History when book.pages > 500 -> "long history of " ^ book.author
  | History -> "history"
  | Science -> "science: " ^ book.title

let rec count_long books =
  match books with
  | [] -> 0
  | book :: rest ->
      let tail = count_long rest in
      if is_long book then tail + 1 else tail

let tokens = [ 1; 2; 3; 42; 0xFF; 0b1010; 0o17 ]

let shapes =
  let area r = 3.14159 *. r *. r in
  [ area 1.0; area 2.0 ]

let () =
  let catalog = Catalog.create () in
  Catalog.add catalog
    {
      title = "Dune";
      author = "Herbert";
      pages = 617;
      price = 12.5;
      category = Fiction;
    };
  Catalog.add catalog
    {
      title = "Emma";
      author = "Austen";
      pages = 474;
      price = 9.0;
      category = Fiction;
    };
  let books = Catalog.all catalog in
  List.iter (fun book -> print_endline (describe book)) books;
  Printf.printf "total: %.2f\n" (Catalog.total catalog);
  Printf.printf "long: %d\n" (count_long books);
  match (try Some (List.hd []) with Empty_catalog -> None) with
  | Some _ -> print_endline "unexpected"
  | None -> print_endline "empty"
