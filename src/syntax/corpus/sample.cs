// A small order service, written for the syntax corpus.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Corpus.Orders
{
    /// <summary>How an order is doing.</summary>
    public enum OrderState
    {
        Draft = 0,
        Placed = 1,
        Shipped = 2,
        Cancelled = -1,
    }

    [Flags]
    public enum Options : byte
    {
        None = 0b0000,
        Gift = 0b0001,
        Express = 0b0010,
        Both = Gift | Express,
    }

    public interface IPriceable
    {
        decimal Total { get; }
        string Describe();
    }

    public record Customer(string Name, string Email, bool Vip);

    /* A line of an order. */
    public class Line : IPriceable
    {
        public const int MaxQuantity = 1_000;
        public static readonly string Currency = "EUR";

        public string Sku { get; init; } = string.Empty;
        public int Quantity { get; set; }
        public decimal UnitPrice { get; set; }
        public Options Options { get; set; }

        public decimal Total => Quantity * UnitPrice;

        public Line(string sku, int quantity, decimal unitPrice, Options options = Options.None)
        {
            Sku = sku;
            Quantity = quantity;
            UnitPrice = unitPrice;
            Options = options;
        }

        public string Describe() =>
            $"{Sku,-10} x{Quantity,3} @ {UnitPrice:0.00} = {Total:0.00} {Currency}";
    }

    public sealed class Order
    {
        private readonly List<Line> _lines = new();
        private static int _nextId = 1;

        public int Id { get; } = _nextId++;
        public Customer Customer { get; }
        public OrderState State { get; private set; } = OrderState.Draft;
        public DateTime Created { get; } = DateTime.UtcNow;

        public Order(Customer customer)
        {
            Customer = customer;
        }

        public Order Add(string sku, int quantity, decimal price, Options options = Options.None)
        {
            if (quantity <= 0 || quantity > Line.MaxQuantity)
                throw new ArgumentOutOfRangeException(nameof(quantity), "quantity out of range");
            _lines.Add(new Line(sku, quantity, price, options));
            return this;
        }

        public decimal Total => _lines.Sum(line => line.Total);

        public void Place()
        {
            if (_lines.Count == 0)
                throw new InvalidOperationException("an empty order cannot be placed");
            State = OrderState.Placed;
        }

        public async Task<string> RenderAsync()
        {
            await Task.Delay(1);
            var builder = new StringBuilder();
            builder.AppendLine($"Order #{Id} for {Customer.Name} <{Customer.Email}>");
            foreach (var line in _lines.OrderByDescending(l => l.Total))
                builder.AppendLine(line.Describe());
            builder.AppendLine($"total: {Total:C}");
            return builder.ToString();
        }

        public IEnumerable<Line> Expensive(decimal floor)
        {
            return from line in _lines
                   where line.Total >= floor && line.Quantity > 1
                   orderby line.Total descending
                   select line;
        }
    }

    public static class Program
    {
        public static async Task Main(string[] args)
        {
            var customer = new Customer("Ada \"Lovelace\"", "ada@example.com", Vip: true);
            var order = new Order(customer)
                .Add("BOLT-01", 12, 0.25m)
                .Add("NUT-02", 4, 0.10m, Options.Express);

            Console.WriteLine("char: '{0}' tab: \"\\t\"", 'x');
            Console.WriteLine(@"verbatim \ path C:\temp is not an escape");
            try
            {
                order.Place();
                string text = await order.RenderAsync();
                Console.Write(text);
            }
            catch (InvalidOperationException ex) when (ex.Message.Contains("empty"))
            {
                Console.Error.WriteLine($"failed: {ex.Message}");
            }
            finally
            {
                Console.WriteLine("done at {0:O}", DateTime.UtcNow);
            }

            const double ratio = 1.5e-3;
            const ulong mask = 0xDEAD_BEEFUL;
            Console.WriteLine($"{ratio:F4} {mask:X} {args.Length switch { 0 => "none", 1 => "one", _ => "many" }}");
        }
    }
}
