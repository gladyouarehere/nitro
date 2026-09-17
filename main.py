import sys


def add(x, y) -> int:
	return x + y


if __name__ == "__main__":
	args = sys.argv
	if len(args) < 3:
		sys.exit("usage python3 main.py")
	a = 1
	b = 5
	print(f"{a} + {b} = {add(a, b)}")
