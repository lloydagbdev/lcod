{-# LANGUAGE OverloadedStrings #-}
-- | A tiny expression evaluator, written for the syntax corpus.
module Sample.Eval
  ( Expr (..),
    Env,
    Result,
    eval,
    render,
  )
where

import Data.Char (isDigit)
import Data.List (foldl')
import qualified Data.Map.Strict as Map

-- | The expressions the evaluator understands.
data Expr
  = Lit Int
  | Var String
  | Add Expr Expr
  | Mul Expr Expr
  | Neg Expr
  | Let String Expr Expr
  | If Expr Expr Expr
  | Call String [Expr]
  deriving (Eq, Show)

type Env = Map.Map String Int

type Result = Either String Int

{- A block comment, for the corpus.
   Nested {- comments -} are fine too. -}
eval :: Env -> Expr -> Result
eval env expr = case expr of
  Lit n -> Right n
  Var name ->
    case Map.lookup name env of
      Just value -> Right value
      Nothing -> Left ("unbound variable: " <> name)
  Add a b -> (+) <$> eval env a <*> eval env b
  Mul a b -> (*) <$> eval env a <*> eval env b
  Neg a -> negate <$> eval env a
  Let name value body ->
    case eval env value of
      Left err -> Left err
      Right n -> eval (Map.insert name n env) body
  If c t e -> do
    test <- eval env c
    if test /= 0 then eval env t else eval env e
  Call name args
    | name == "max" -> maximum <$> mapM (eval env) args
    | otherwise -> Left ("unknown function: " ++ name)

-- | Render a result for a terminal.
render :: Result -> String
render (Left err) = "error: " <> err
render (Right n)
  | n < 0 = "negative " <> show n
  | otherwise = show n

-- | Squaring through a list comprehension.
squares :: [Int] -> [Int]
squares xs = [x * x | x <- xs, x > 0, even x]

-- | A fold over the numbers, with a lambda.
total :: [Int] -> Int
total = foldl' (\acc x -> acc + x) 0

fact :: Int -> Int
fact 0 = 1
fact n = n * fact (n - 1)

firstDigit :: String -> Maybe Char
firstDigit text =
  case filter isDigit text of
    c : _ -> Just c
    [] -> Nothing

main :: IO ()
main = do
  let env = Map.fromList [("x", 3), ("y", 4)]
  print (eval env (Add (Var "x") (Mul (Var "y") (Lit 2))))
  mapM_ (putStrLn . render) [eval env (Var "z"), eval env (Lit 42)]
  print (squares [1 .. 10])
  print (total [1, 2, 3])
  print (fact 6)
  print (firstDigit "abc7def")
