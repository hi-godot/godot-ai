@tool
extends McpTestSuite

## Lives one folder below res://tests/ on purpose: a test_run that reports
## this suite proves discovery walks subdirectories (#1233). Its partner,
## test_suite_discovery.gd, pins the walk's rules on a scratch tree.


func suite_name() -> String:
	return "nested_suite"


func test_runs_from_a_subdirectory() -> void:
	assert_eq(
		(get_script() as Script).resource_path,
		"res://tests/discovery/test_nested_suite.gd",
		"this suite is only reachable through a recursive walk",
	)
