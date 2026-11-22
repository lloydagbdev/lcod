(** The public interface of the shop catalog, written for the syntax corpus. *)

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

val category_name : category -> string
(** The lowercase name of a category. *)

val is_long : book -> bool

val discounted : book -> float -> book

module Catalog : sig
  type t

  val create : unit -> t

  val add : t -> book -> unit

  val all : t -> book list

  val search : t -> string -> book list

  val total : t -> float
end

module type STORAGE = sig
  type store

  val load : string -> store

  val save : store -> unit
end

val describe : book -> string

val count_long : book list -> int

val tokens : int list

val shapes : float list

val category_of : string -> category option

val price_with_tax : book -> float -> float

val format_report : book list -> string

val empty : book list

val find : book list -> string -> book option
